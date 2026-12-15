// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DeployConfig} from "./DeployConfig.sol";
import {Config, Deployed, MarketSpec, Prior, Recorded, Todo} from "./DeployTypes.sol";
import {Artifacts} from "../olo/Artifacts.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {IOloSentinel} from "olobook/sentinel/IOloSentinel.sol";
import {OloSlots} from "olobook/src/OloTypes.sol";
import {
    C_KEY_MASK,
    C_MAKER_BPS,
    C_MAKER_BPS_FIELD,
    C_MARKET_ID,
    C_VERSION,
    Market,
    MarketLib,
    MarketWord
} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

using MarketLib for MarketWord;

/// @notice What a DeployOlo run will do, decided before it sends anything: each market checked as `listMarketQuote`
/// would take it and its config word C predicted, or found on the book (`predictConfigs`), and on a book that exists
/// what is left besides the listings (`_todo`: shares, the fee floor, the listing fee, the handovers, the sentinel).
/// Everything here only reads.
abstract contract DeployPlan is DeployConfig {
    /// The registry's last token id: a listing that would register a token past it reverts TokenRegistryFull.
    uint256 internal constant MAX_TOKEN_ID = MarketLib.MAX_TOKEN_ID;
    /// C's market id, bits 224-255: K without it is a market's pair, spacing and minQuote.
    uint256 internal constant ID_FIELD = uint256(type(uint32).max) << C_MARKET_ID;
    /// C's version, bits 208-223.
    uint256 internal constant VERSION_FIELD = uint256(type(uint16).max) << C_VERSION;

    // ---------------------------------------------------------------- markets

    /// Each market's config word C, after checking it as `listMarketQuote` would (v1-core's src/OloBookExt.sol), in
    /// its order: the significant figures and the fee in range (BadMarketConfig); a fee at least the floor it lists
    /// under (FeeTooLow; `_checkFloor`); the base, then the quote, registered or a token with code (BadMarketConfig)
    /// the registry has room for (TokenRegistryFull); base and quote two tokens (BadMarketConfig); no listing
    /// parameters twice in the input (MarketExists). minQuote must fit the call's uint96. With BOOK a market whose
    /// listing parameters the book listed already is found, not listed again (`found`, `_foundId`: its listing word,
    /// OLO_INDEXING 2, and its key K): its C is the book's current one (`configOf`, any fee, share and version), and
    /// no listing refusal but a repeat in the input applies to it (floors bind listings only). Then, with BOOK and
    /// without ALLOW_LOOKALIKE, a market to list beside a look-alike (`_lookAlike`) stops the run. The listing fee is
    /// the book's at the time (`_list`). The token ids are the registry's (OLO_INDEXING 1.3): a token keeps its id; a
    /// new one takes the next, base then quote, in listing order. C is the listing parameters (MarketLib.encode) with
    /// the share the listing gets (`_listShare`) at bits 174-187, version 1 at 208-223 and, in its top 4 bytes, the id
    /// the listing assigns: marketCount + 1, in the order of the markets this run lists (OLO_INDEXING 1.1). Reverts
    /// with the market and the reason; nothing has been sent then.
    function predictConfigs(Config memory cfg) public view returns (uint256[] memory cs, bool[] memory found) {
        uint256 n = cfg.markets.length;
        cs = new uint256[](n);
        found = new bool[](n);
        uint256[] memory listings = new uint256[](n); // each market's listing parameters
        address[] memory fresh = new address[](2 * n); // tokens a listing registers, in order
        uint256 nFresh;
        uint256 count = cfg.book == address(0) ? 0 : IOloBook(cfg.book).tokenCount();
        uint256 markets = cfg.book == address(0) ? 0 : IOloBook(cfg.book).marketCount();
        for (uint256 i; i < n; ++i) {
            MarketSpec memory m = cfg.markets[i];
            _checkSpec(i, m);
            uint256 id = _foundId(cfg.book, i, m);
            if (id == 0) _checkFloor(cfg, i, m);
            uint256 baseId;
            uint256 quoteId;
            (baseId, nFresh) = _register(cfg.book, i, "base", m.base, fresh, nFresh, count);
            (quoteId, nFresh) = _register(cfg.book, i, "quote", m.quote, fresh, nFresh, count);
            require(m.base != m.quote, _refusal(i, "base is quote", "BadMarketConfig"));
            listings[i] = _paramsOf(baseId, quoteId, m);
            for (uint256 j; j < i; ++j) {
                require(
                    listings[j] != listings[i],
                    _refusal(i, string.concat("the same parameters as market ", vm.toString(j)), "MarketExists")
                );
            }
            if (id != 0) {
                found[i] = true;
                cs[i] = MarketWord.unwrap(IOloBook(cfg.book).configOf(uint32(id)));
                continue;
            }
            id = ++markets;
            require(id <= type(uint32).max, _refusal(i, "no market id left", "an overflow panic"));
            cs[i] = listings[i] | (uint256(_listShare(cfg, m)) << C_MAKER_BPS) | (uint256(1) << C_VERSION)
                | (id << C_MARKET_ID);
        }
        if (cfg.book == address(0) || cfg.allowLookAlike) return (cs, found);
        for (uint256 i; i < n; ++i) {
            if (found[i]) continue;
            uint256 other = _lookAlike(IOloBook(cfg.book), listings[i], cs, found);
            require(
                other == 0,
                _refusal(
                    i,
                    string.concat(
                        "no market has these listing parameters, but market ",
                        vm.toString(other),
                        " has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)"
                    ),
                    ""
                )
            );
        }
    }

    /// The share a market this run lists gets (OLO_INDEXING 1.7): its pair's own when the owner set one, else the
    /// global share as the run leaves it (GLOBAL_MAKER_BPS, required on a new book, set before the listings; else the
    /// book's).
    function _listShare(Config memory cfg, MarketSpec memory m) internal view returns (uint16) {
        if (cfg.book == address(0)) return cfg.globalShareBps;
        IOloBook book = IOloBook(cfg.book);
        return _shareTarget(book, m, cfg.setGlobalShare ? cfg.globalShareBps : _globalMakerBps(book));
    }

    /// The id of the market the book (`book`, 0: none) listed with `m`'s listing parameters, 0 when it listed none
    /// (a token it has not registered: none): their listing word (OLO_INDEXING 2: the id, written once by the
    /// listing, and no fee or share change moves it), read with `vm.load` (one read, however many markets the book
    /// has), then matched by the market's key K, C without its tag (the token ids, the spacing, minQuote, the id),
    /// which no change moves either. The tag (the fee, the share, the version) is not compared: a market the owner
    /// changed since its listing is still found. A word naming a market of another key stops the run.
    function _foundId(address book, uint256 i, MarketSpec memory m) internal view returns (uint256 id) {
        if (book == address(0)) return 0;
        uint256 baseId = IOloBook(book).tokenId(m.base);
        uint256 quoteId = IOloBook(book).tokenId(m.quote);
        if (baseId == 0 || quoteId == 0) return 0;
        uint256 params = _paramsOf(baseId, quoteId, m);
        id = uint256(vm.load(book, bytes32(OloSlots.listingSlot(MarketWord.wrap(params)))));
        if (id == 0) return 0;
        require(
            MarketWord.unwrap(IOloBook(book).configOf(uint32(id))) & C_KEY_MASK
                == (params & C_KEY_MASK) | (id << C_MARKET_ID),
            _refusal(i, string.concat("its listing word names market ", vm.toString(id), ", of another key"), "")
        );
    }

    /// The first market of `book` whose key without the id is `params`' (the same pair, spacing and minQuote, so a
    /// listing of `params` would make a second market of them at another fee) and that no market of this run's
    /// configuration is (found by its listing word: a run listing one pair at two fees resumes), or 0.
    function _lookAlike(IOloBook book, uint256 params, uint256[] memory cs, bool[] memory found)
        internal
        view
        returns (uint256)
    {
        uint256 want = params & C_KEY_MASK;
        uint256 n = book.marketCount();
        for (uint256 id = 1; id <= n; ++id) {
            if (MarketWord.unwrap(book.configOf(uint32(id))) & C_KEY_MASK & ~ID_FIELD != want) continue;
            bool configured;
            for (uint256 j; j < cs.length && !configured; ++j) {
                configured = found[j] && cs[j] >> C_MARKET_ID == id;
            }
            if (!configured) return id;
        }
        return 0;
    }

    /// `m`'s listing parameters as a word: the book's own encoding (MarketLib.encode: the tokens, the fee, the spacing
    /// and minQuote; no share, version or id).
    function _paramsOf(uint256 baseId, uint256 quoteId, MarketSpec memory m) internal pure returns (uint256) {
        return MarketWord.unwrap(
            MarketLib.encode(
                Market({
                    baseId: uint32(baseId),
                    quoteId: uint32(quoteId),
                    feePpm: uint24(m.feePpm),
                    spacing: PriceGrid.spacingOf(uint8(m.sigFigs)),
                    minQuote: uint96(m.minQuote)
                })
            )
        );
    }

    /// The book's first refusals of one market's parameters, in its order (OLO_INDEXING 1.1): the significant figures
    /// and the fee bound; and what its call's types cannot carry.
    function _checkSpec(uint256 i, MarketSpec memory m) internal pure {
        string memory e = "BadMarketConfig";
        require(
            m.minQuote <= type(uint96).max,
            _refusal(i, string.concat("minQuote ", vm.toString(m.minQuote), " above 2^96 - 1"), "")
        );
        require(
            m.positionsToWarm <= uint256(type(uint32).max) + 1,
            _refusal(i, string.concat("positionsToWarm ", vm.toString(m.positionsToWarm), " above 2^32"), "")
        );
        require(
            m.sigFigs >= PriceGrid.MIN_SIG_FIGS && m.sigFigs <= PriceGrid.MAX_SIG_FIGS,
            _refusal(i, string.concat("sigFigs ", vm.toString(m.sigFigs), " outside 3 .. 6"), e)
        );
        require(
            m.feePpm <= MAX_FEE_PPM, _refusal(i, string.concat("feePpm ", vm.toString(m.feePpm), " above 1000000"), e)
        );
    }

    /// The fee floor a listing of `m` meets when the run lists it, FeeTooLow below it: on a new book the floor it is
    /// born with (GLOBAL_FEE_FLOOR); with BOOK the pair's own when the owner set one, else the global floor as the run
    /// leaves it (GLOBAL_FEE_FLOOR when given, set before the listings; else the book's), as `pairDefaultsOf` gives it.
    function _checkFloor(Config memory cfg, uint256 i, MarketSpec memory m) internal view {
        uint256 floor = cfg.globalFloorPpm;
        bool pairSet;
        if (cfg.book != address(0)) {
            uint24 onBook; // the floor a listing meets on the book now
            (onBook,, pairSet,,,) = IOloBook(cfg.book).pairDefaultsOf(m.base, m.quote);
            if (pairSet || !cfg.setGlobalFloor) floor = onBook;
        }
        if (m.feePpm < floor) revert(_belowFloor(i, m.feePpm, floor, pairSet));
    }

    /// `_checkFloor`'s refusal: `market <i>: feePpm <fee> below the <pair's|global> fee floor <floor> (...)`.
    function _belowFloor(uint256 i, uint256 feePpm, uint256 floor, bool pairSet) internal pure returns (string memory) {
        return _refusal(
            i,
            string.concat(
                "feePpm ",
                vm.toString(feePpm),
                " below the ",
                pairSet ? "pair's" : "global",
                " fee floor ",
                vm.toString(floor)
            ),
            "FeeTooLow"
        );
    }

    /// `market <i>: <what> (listMarketQuote reverts <err>)`.
    function _refusal(uint256 i, string memory what, string memory err) internal pure returns (string memory) {
        return string.concat(
            "market ",
            vm.toString(i),
            ": ",
            what,
            bytes(err).length == 0 ? "" : string.concat(" (listMarketQuote reverts ", err, ")")
        );
    }

    /// The registry id `token` (the market's `side`) has or takes, as `_registerToken` gives it: a token the registry
    /// does not hold yet needs code (BadMarketConfig) and an id up to 2^32 - 1 (TokenRegistryFull).
    function _register(
        address book,
        uint256 i,
        string memory side,
        address token,
        address[] memory fresh,
        uint256 nFresh,
        uint256 count
    ) internal view returns (uint256 id, uint256) {
        if (book != address(0)) {
            id = IOloBook(book).tokenId(token);
            if (id != 0) return (id, nFresh);
        }
        for (uint256 k; k < nFresh; ++k) {
            if (fresh[k] == token) return (count + k + 1, nFresh);
        }
        require(token.code.length != 0, _refusal(i, string.concat(side, " has no code"), "BadMarketConfig"));
        id = count + nFresh + 1;
        require(id <= MAX_TOKEN_ID, _refusal(i, "the token registry is full", "TokenRegistryFull"));
        fresh[nFresh] = token;
        return (id, nFresh + 1);
    }

    // ------------------------------------------------------------ what is left

    /// What is left to do on `book` for `cfg` besides the listings: a found market's share (`_shareTarget`), the
    /// global share and fee floor, the listing fee and the book's handover (the router has no owner, so none of its).
    /// With SENTINEL_ADMIN: a sentinel of the book that
    /// owns it is checked against the configuration (or the run stops: a change is the sentinel's op now), one the
    /// book proposed is checked and accepted, else one is deployed and handed the book.
    function _todo(IOloBook book, Deployed memory d, Config memory cfg) internal view returns (Todo memory t) {
        uint256 n = cfg.markets.length;
        t.setShare = new bool[](n);
        t.shares = new uint16[](n);
        t.setGlobal = cfg.setGlobalShare && _globalMakerBps(book) != cfg.globalShareBps;
        t.setFloor = cfg.setGlobalFloor && _globalFeeFloor(book) != cfg.globalFloorPpm;
        for (uint256 i; i < n; ++i) {
            if (!d.found[i] || !cfg.setGlobalShare) continue;
            t.shares[i] = _shareTarget(book, cfg.markets[i], cfg.globalShareBps);
            t.setShare[i] = MarketWord.wrap(d.configs[i]).makerBps() != t.shares[i];
            if (t.setShare[i]) t.ownerWrites = true;
        }
        t.setFee = cfg.setListingFee && book.listingFeeCurrent() != cfg.listingFee;
        t.propose = _handover(address(book), cfg.newOwner);
        if (cfg.sentinelAdmin != address(0)) {
            IOwned2Step owned = IOwned2Step(address(book));
            if (_isSentinelOf(address(book), owned.owner())) {
                // handed over: the sentinel is as configured, or the run stops; a change is the sentinel's op now
                _requireConfigured(IOloSentinel(owned.owner()), cfg, "BOOK's sentinel has", true);
            } else if (_isSentinelOf(address(book), owned.pendingOwner())) {
                // a run that stopped between the proposal and the accept: its sentinel, if it is as configured
                t.acceptSentinel = owned.pendingOwner();
                _requireConfigured(
                    IOloSentinel(t.acceptSentinel), cfg, "BOOK's proposed owner is a sentinel with", false
                );
            } else {
                t.deploySentinel = true;
            }
        }
        if (t.setGlobal || t.setFloor || t.setFee || t.propose || t.deploySentinel) t.ownerWrites = true;
    }

    /// Reverts unless the sentinel `s` has the configured admin, guardian and delay. `who` opens each refusal ("BOOK's
    /// sentinel has", "BOOK's proposed owner is a sentinel with"); for a sentinel that owns the book (`owns`) it also
    /// names the sentinel's op that would change the term, since a change is that op now.
    function _requireConfigured(IOloSentinel s, Config memory cfg, string memory who, bool owns) internal view {
        require(s.admin() == cfg.sentinelAdmin, _otherThan(who, "admin", "SENTINEL_ADMIN", owns ? "transferAdmin" : ""));
        require(
            s.guardian() == cfg.sentinelGuardian,
            _otherThan(who, "guardian", "SENTINEL_GUARDIAN", owns ? "setGuardian" : "")
        );
        require(s.delay() == cfg.sentinelDelay, _otherThan(who, "delay", "SENTINEL_DELAY", owns ? "setDelay" : ""));
    }

    /// `<who> another <term> than <env>`, then `: a change is the sentinel's op (<op>)` when `op` is given.
    function _otherThan(string memory who, string memory term, string memory env, string memory op)
        internal
        pure
        returns (string memory)
    {
        return string.concat(
            who,
            " another ",
            term,
            " than ",
            env,
            bytes(op).length == 0 ? "" : string.concat(": a change is the sentinel's op (", op, ")")
        );
    }

    /// The owner calls `t` has left on the book, as the sentinel's admin would schedule them:
    /// `setGlobalMakerShare(8000), setMarketMakerShare(2, 8000), ...`.
    function _ownerCalls(Config memory cfg, Deployed memory d, Todo memory t) internal pure returns (string memory s) {
        if (t.setGlobal) {
            s = _and(s, string.concat("setGlobalMakerShare(", vm.toString(uint256(cfg.globalShareBps)), ")"));
        }
        if (t.setFloor) {
            s = _and(s, string.concat("setGlobalFeeFloor(", vm.toString(uint256(cfg.globalFloorPpm)), ")"));
        }
        for (uint256 i; i < t.setShare.length; ++i) {
            if (!t.setShare[i]) continue;
            s = _and(
                s,
                string.concat(
                    "setMarketMakerShare(",
                    vm.toString(d.configs[i] >> C_MARKET_ID),
                    ", ",
                    vm.toString(uint256(t.shares[i])),
                    ")"
                )
            );
        }
        if (t.setFee) s = _and(s, string.concat("setCurrentListingFee(", vm.toString(uint256(cfg.listingFee)), ")"));
        if (t.propose) s = _and(s, string.concat("transferOwnership(", vm.toString(cfg.newOwner), ")"));
    }

    function _and(string memory s, string memory call) internal pure returns (string memory) {
        return bytes(s).length == 0 ? call : string.concat(s, ", ", call);
    }

    /// Whether proposing `newOwner` on `owned` is left to do: given, and neither its owner nor its pending owner.
    function _handover(address owned, address newOwner) internal view returns (bool) {
        return newOwner != address(0) && IOwned2Step(owned).owner() != newOwner
            && IOwned2Step(owned).pendingOwner() != newOwner;
    }

    /// The router this run would deploy, when the record's or this book's candidate's holds it already: an address
    /// whose runtime code is this build's with this run's book and WETH, byte for byte (the record's first, else the
    /// candidate's, which may have landed while the rest of its run did not: no second deployment of the same code).
    /// Book and WETH are immutables in that code, so the code hash answers for them too, and no getter is called: an
    /// address that holds other code (another build, whose entries differ, or a contract whose `book()` returns
    /// nothing or garbage) is replaced, never decoded. The expected code is the artifact deployed here, before the
    /// broadcast and so sent nowhere, with the same book and WETH; it is built only when one of the two addresses holds
    /// code. 0: none, the run deploys one.
    function _routerOf(Prior memory p, Config memory cfg) internal returns (address) {
        bool recorded = p.router.code.length != 0;
        bool candidate = p.pendingRouter.code.length != 0;
        if (!recorded && !candidate) return address(0);
        // this build's router with WETH exists only once WETH has a registry id (WethNotListed): none to keep before
        if (cfg.weth != address(0) && IOloBook(cfg.book).tokenId(cfg.weth) == 0) return address(0);
        bytes32 want = vm.deployCode(cfg.routerArtifact, abi.encode(cfg.book, cfg.weth)).codehash;
        if (recorded && p.router.codehash == want) return p.router;
        if (candidate && p.pendingRouter.codehash == want) return p.pendingRouter;
        return address(0);
    }

    /// The router a run without ROUTER carries over, with its WETH and the code hash it is recorded with: this book's
    /// candidate's beside the record when that one landed (code there with the candidate's recorded hash: an upgrade
    /// not yet promoted, which a run that wrote the record's back over the candidate would lose), else the record's.
    /// A record's router with no recorded hash (a record without `routerCodeHash`) is never vouched for by the
    /// code its address holds now: `deploy` asks for ROUTER then.
    function _carried(Prior memory p) internal view returns (address router, address weth, bytes32 hash) {
        if (
            p.pendingRouter != address(0) && p.pendingRouter.code.length != 0
                && p.pendingRouter.codehash == p.pendingRouterCodeHash
        ) return (p.pendingRouter, p.pendingWeth, p.pendingRouterCodeHash);
        return (p.router, p.weth, p.routerCodeHash);
    }

    /// The factory of `art` (BROKER_FACTORY_ART or FLIP_FACTORY_ART) this run would deploy (FACTORIES) with the
    /// constructor arguments `args` (the book; the FlipStrategyFactory's, the book and its BrokerFactory), when the
    /// record's (`r`) or this book's candidate's (`c`) is one already: this build's factory with those arguments, its
    /// implementation too (`_sameBuild`). Built only when one of the two addresses holds code. 0: none, the run deploys
    /// one.
    function _factoryOf(Recorded memory r, Recorded memory c, string memory art, bytes memory args)
        internal
        returns (address)
    {
        bool recorded = r.addr.code.length != 0;
        bool candidate = c.addr.code.length != 0;
        if (!recorded && !candidate) return address(0);
        address want = vm.deployCode(art, args);
        if (recorded && _sameBuild(r.addr, want)) return r.addr;
        if (candidate && _sameBuild(c.addr, want)) return c.addr;
        return address(0);
    }

    /// Whether the factory at `have` is the factory `want` deployed here (sent nowhere), its implementation too, up to
    /// their addresses. A factory's code holds its implementation's address (CloneFactory), and the implementation's
    /// holds the factory's and its own (FixedOwnerClone) beside the book: so `want`'s code and its implementation's,
    /// with `want`'s address and its implementation's replaced by `have`'s and its implementation's, must be theirs.
    /// Each factory's implementation is the first contract it created (CREATE at nonce 1). Only code is compared:
    /// nothing at `have` is called.
    function _sameBuild(address have, address want) internal view returns (bool) {
        address haveImpl = vm.computeCreateAddress(have, 1);
        address wantImpl = vm.computeCreateAddress(want, 1);
        if (haveImpl.code.length == 0) return false;
        return _codeAs(have, want, [want, wantImpl], [have, haveImpl])
            && _codeAs(haveImpl, wantImpl, [want, wantImpl], [have, haveImpl]);
    }

    /// Whether `a`'s runtime code is `b`'s with each address of `from` replaced by the one at its index in `to`: the
    /// code as hex text, each address as the 40 hex digits its 20 bytes are there.
    function _codeAs(address a, address b, address[2] memory from, address[2] memory to) internal view returns (bool) {
        string memory code = vm.toString(b.code);
        for (uint256 i; i < 2; ++i) {
            code = vm.replace(code, _hex40(from[i]), _hex40(to[i]));
        }
        return keccak256(bytes(code)) == keccak256(bytes(vm.toString(a.code)));
    }

    /// `a` as the 40 lower-case hex digits its 20 bytes are in code.
    function _hex40(address a) internal pure returns (string memory) {
        return vm.replace(vm.toLowercase(vm.toString(a)), "0x", "");
    }

    /// The contract a run without UNCROSS (or FACTORIES) carries over, with the code hash it is recorded with: this
    /// book's candidate's beside the record when it landed (code there with the candidate's recorded hash), else the
    /// record's, as `_carried` does for the router.
    function _carriedOf(Recorded memory r, Recorded memory c) internal view returns (Recorded memory) {
        if (c.addr != address(0) && c.addr.code.length != 0 && c.addr.codehash == c.codeHash) return c;
        return r;
    }

    /// Whether WETH has a registry id when the run deploys its router, after the listings: on the book already (a run
    /// with BOOK), or a token of a market this run lists (one not found listed).
    function _wethListedBy(Config memory cfg, bool[] memory found) internal view returns (bool) {
        if (cfg.book != address(0) && IOloBook(cfg.book).tokenId(cfg.weth) != 0) return true;
        for (uint256 i; i < cfg.markets.length; ++i) {
            if (!found[i] && (cfg.markets[i].base == cfg.weth || cfg.markets[i].quote == cfg.weth)) return true;
        }
        return false;
    }

    /// Whether `a` is an OloSentinel of `book`: a contract whose `book()` is it. A wallet, a multisig and the book
    /// itself are not. By that getter alone, not by its code: a contract that answers it passes (DEPLOY_OLO.md, section
    /// 4, has the operator check the code before a rerun accepts one).
    function _isSentinelOf(address book, address a) internal view returns (bool) {
        if (a.code.length == 0) return false;
        (bool ok, bytes memory ret) = a.staticcall(abi.encodeCall(IOloSentinel.book, ()));
        return ok && ret.length == 32 && abi.decode(ret, (address)) == book;
    }

    /// The share a listing of `m`'s pair gets with the global share at `globalBps`: the pair's own when the owner set
    /// one (`setPairMakerShare`, 0 included), else the global share. A found market is brought to it, so a rerun
    /// applies the listing's rule and leaves a market listed at its pair's share as it is.
    function _shareTarget(IOloBook book, MarketSpec memory m, uint256 globalBps) internal view returns (uint16) {
        (,,, uint16 pairBps,, bool pairSet) = book.pairDefaultsOf(m.base, m.quote);
        return pairSet ? pairBps : uint16(globalBps);
    }

    /// `c` as `setMarketMakerShare(id, bps)` leaves it: the share field `bps`, the version one more.
    function _nextVersion(uint256 c, uint16 bps) internal pure returns (uint256) {
        uint256 version = (c & VERSION_FIELD) >> C_VERSION;
        return (c & ~(C_MAKER_BPS_FIELD | VERSION_FIELD)) | (uint256(bps) << C_MAKER_BPS) | ((version + 1) << C_VERSION);
    }

    /// The book's global maker share: `pairDefaultsOf` returns it for any pair.
    function _globalMakerBps(IOloBook book) internal view returns (uint256 globalBps) {
        (,,,, globalBps,) = book.pairDefaultsOf(address(0), address(1));
    }

    /// The book's global fee floor, in ppm: `pairDefaultsOf` returns it for any pair.
    function _globalFeeFloor(IOloBook book) internal view returns (uint256 globalFloorPpm) {
        (, globalFloorPpm,,,,) = book.pairDefaultsOf(address(0), address(1));
    }
}
