// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {IOloRouter} from "../../src/router/IOloRouter.sol";
import {IBrokerModuleFactory} from "../../src/broker/IBrokerModule.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {MockWETH} from "../olo/MockWETH.sol";
import {MockPermitERC20} from "../olo/MockPermitERC20.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {BatchView} from "olobook/test/BatchView.sol";
import {OloJson} from "../olo/OloJson.sol";
import {Artifacts} from "../olo/Artifacts.sol";
import {IOloSentinel} from "olobook/sentinel/IOloSentinel.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The devnet's ground: its roles (anvil's accounts), markets, ticks and tokens, the state every phase loads back
/// from the chain and the JSON (`_load`), each market's versions as it makes them, the deploy, the calls the scenarios
/// send (`_place`, `_take`, `_mb`, ...) and the refusals they try on a snapshot. Every module builds on it.
abstract contract DevnetBase is Script {
    string internal constant DEFAULT_OUT = "deployments/devnet.json";
    string internal constant ANVIL_MNEMONIC = "test test test test test test test test test test test junk";

    // roles: anvil account indices
    uint256 internal constant D = 0; // deployer: the book's first owner and fee recipient (the router has none); the

    // sentinel's first guardian
    uint256 internal constant M1 = 1;
    uint256 internal constant M2 = 2;
    uint256 internal constant M3 = 3;
    uint256 internal constant M4 = 4;
    uint256 internal constant T1 = 5;
    uint256 internal constant T2 = 6;
    uint256 internal constant T3 = 7; // also the sentinel's guardian after its change
    uint256 internal constant OWNER = 8; // the owner after the handovers, and the sentinel's first admin
    uint256 internal constant ADMIN = 9; // the fee recipient after the change, the sentinel's admin after its change
    uint256 internal constant N_ROLES = 10;

    // markets, by id
    uint32 internal constant WETH_USDC = 1; // 300 ppm, 6 figures, minQuote 1 USDC
    uint32 internal constant WBTC_USDC = 2; // 500 ppm, 6 figures, minQuote 1 USDC
    uint32 internal constant USDT_USDC = 3; // 50 ppm (the birth floor), 6 figures, minQuote 1 wei
    uint32 internal constant WETH_USDC_5 = 4; // 0.1%, 5 figures, minQuote 10 USDC: split routes
    uint32 internal constant BIG_USDC = 5; // 50 ppm (the birth floor), 6 figures, minQuote 0: orders of q up to 19
    uint32 internal constant WETH_USDC_4 = 6; // market 1's fee and minQuote at 4 figures: makers every 100th tick
    uint32 internal constant WBTC_USDC_3 = 7; // market 2's at 3: every 1000th
    uint32 internal constant WBTC_USDT = 8; // 30 ppm: listed at its pair's floor, under the global floor
    uint32 internal constant WETH_USDT = 9; // 0 ppm: its pair's floor of 0; its pair's share
    uint32 internal constant WBTC_USDC_600 = 10; // WBTC/USDC at 600 ppm: a taker's listing at the fee market 2 moved to

    /// The tokens the devnet registers (WETH, USDC, WBTC, USDT, BIG, in that order of their ids).
    uint256 internal constant N_TOKENS = 5;

    uint256 internal constant E = 26_250_000; // WETH $2,500
    uint256 internal constant B = 36_550_000; // WBTC $65,000
    uint256 internal constant U = 34_200_000; // USDT 1.0
    uint256 internal constant G = 15_300_000; // BIG $0.001

    /// 0.01 WBTC, $650: a batch scenario's step of size.
    uint256 internal constant L = 1e6;

    /// The listing fee markets 6 and 7 pay.
    uint80 internal constant LISTING_FEE = 0.01 ether;

    /// The global fee floor the book is born with, in ppm: markets 3 and 5 list at it.
    uint24 internal constant DEVNET_FEE_FLOOR = 50;

    /// The book's market registry (OLO_INDEXING 2): market id's current C at storage slot REGISTRY + id.
    uint256 internal constant REGISTRY = 10;

    /// The sentinel's delay at its deployment, and after its `setDelay` op.
    uint256 internal constant DELAY = 1 days;
    uint256 internal constant DELAY_2 = 2 days;

    uint256[N_ROLES] internal pk;
    address[N_ROLES] internal a;
    IOloBook internal book;
    address internal ext;
    address internal router;
    MockWETH internal weth;
    MockPermitERC20 internal usdc;
    MockERC20 internal wbtc;
    MockERC20 internal usdt;
    MockERC20 internal big;

    /// The registry's count before the devnet's first listing (0; `--high-ids`: 2^32 - 1 - N_TOKENS, so the last token
    /// takes the registry's last id) and the tokens' ids.
    uint256 internal idBase;
    uint256 internal wethId;
    uint256 internal usdcId;
    uint256 internal wbtcId;
    uint256 internal usdtId;
    uint256 internal bigId;

    /// Each market's current C (`configOf`), and every version's C, version 1 first (OLO_INDEXING 1.1: the C of a
    /// version is its MarketListed's or its MarketConfigSet's; the book keeps the current one only).
    mapping(uint32 => MarketWord) internal cfg;
    mapping(uint32 => MarketWord[]) internal vers;
    uint32 internal nMarkets;

    /// The book's first transaction's block (the JSON's startBlock): where the phases read the book's logs from.
    uint256 internal startBlock;

    /// The sentinel the scenario hands the book to (the round trip's: the devnet ends owned by OWNER again).
    IOloSentinel internal sentinel;

    /// The Broker's factory and FlipStrategy's (the shipping build's, out-broker/), deployed with the book: the FTM
    /// phase's clone and strategy are theirs (the JSON's `ftm`).
    address internal brokerFactory;
    address internal flipFactory;

    function _out() internal view returns (string memory) {
        return vm.envOr("DEVNET_JSON", string(DEFAULT_OUT));
    }

    function _keys() internal {
        string memory mnemonic = vm.envOr("MNEMONIC", string(ANVIL_MNEMONIC));
        for (uint32 i; i < N_ROLES; ++i) {
            pk[i] = vm.deriveKey(mnemonic, i);
            a[i] = vm.addr(pk[i]);
        }
    }

    /// The devnet after its scenario: the book, the router, the tokens (the JSON's, in id order), every market and
    /// every version of each (from the book's logs), and the sentinel the scenario handed the book to.
    function _load() internal {
        string memory json = vm.readFile(_out());
        startBlock = vm.parseJsonUint(json, ".startBlock");
        _loadBook(json);
        _setTokens(json, ".tokens", ".address");
        _tokenIds(book.tokenId(address(weth)) - 1);
        _loadVersions();
        _cfgs();
        _loadSentinel();
    }

    /// Every version's C of every market from the book's logs since startBlock (OLO_INDEXING 5.7: the book keeps the
    /// current C only): MarketListed's, version 1, then each MarketConfigSet's in log order, each the next version.
    function _loadVersions() internal {
        bytes32[] memory topic = new bytes32[](1);
        topic[0] = IOloBookBase.MarketListed.selector;
        Vm.EthGetLogs[] memory logs = vm.eth_getLogs(startBlock, block.number, address(book), topic);
        for (uint256 i; i < logs.length; ++i) {
            uint32 id = uint32(uint256(logs[i].topics[1]));
            (,, uint256 c) = abi.decode(logs[i].data, (address, address, uint256));
            require(vers[id].length == 0 && MarketWord.wrap(c).version() == 1, "devnet: MarketListed is version 1");
            vers[id].push(MarketWord.wrap(c));
        }
        topic[0] = IOloBookBase.MarketConfigSet.selector;
        logs = vm.eth_getLogs(startBlock, block.number, address(book), topic);
        for (uint256 i; i < logs.length; ++i) {
            uint32 id = uint32(uint256(logs[i].topics[1]));
            (uint16 version, uint256 c) = abi.decode(logs[i].data, (uint16, uint256));
            require(version == vers[id].length + 1, "devnet: each MarketConfigSet the market's next version");
            vers[id].push(MarketWord.wrap(c));
        }
    }

    /// The sentinel `scenario()` handed the book to: the first owner the book proposed that is an OloSentinel of it.
    function _loadSentinel() internal {
        bytes32[] memory topic = new bytes32[](1);
        topic[0] = IOwned2Step.OwnerProposed.selector;
        Vm.EthGetLogs[] memory logs = vm.eth_getLogs(startBlock, block.number, address(book), topic);
        for (uint256 i; i < logs.length; ++i) {
            address proposed = address(uint160(uint256(logs[i].topics[1])));
            if (proposed.code.length == 0) continue;
            (bool ok, bytes memory ret) = proposed.staticcall(abi.encodeCall(IOloSentinel.book, ()));
            if (ok && ret.length == 32 && abi.decode(ret, (address)) == address(book)) {
                sentinel = IOloSentinel(proposed);
                return;
            }
        }
        revert("devnet: the scenario's sentinel, an owner the book proposed");
    }

    /// The deploy phase's book, router and mock tokens (its JSON's `mocks`), before any listing.
    function _loadMocks() internal {
        string memory json = vm.readFile(_out());
        _loadBook(json);
        _setTokens(json, ".mocks", "");
        _tokenIds(book.tokenCount());
    }

    function _loadBook(string memory json) internal {
        book = IOloBook(vm.parseJsonAddress(json, ".book"));
        ext = book.ext();
        router = abi.decode(vm.parseJson(json, ".router"), (address));
        brokerFactory = vm.parseJsonAddress(json, ".ftm.brokerFactory");
        flipFactory = vm.parseJsonAddress(json, ".ftm.flipStrategyFactory");
    }

    /// WETH, USDC, WBTC, USDT, BIG: the addresses at `key`[0 .. 4]`member`.
    function _setTokens(string memory json, string memory key, string memory member) internal {
        address[N_TOKENS] memory t;
        for (uint256 i; i < N_TOKENS; ++i) {
            t[i] = vm.parseJsonAddress(json, string.concat(key, "[", vm.toString(i), "]", member));
        }
        weth = MockWETH(payable(t[0]));
        usdc = MockPermitERC20(t[1]);
        wbtc = MockERC20(t[2]);
        usdt = MockERC20(t[3]);
        big = MockERC20(t[4]);
    }

    /// The tokens' ids from the registry's count before the first listing: base + 1 .. base + 5, in listing order.
    function _tokenIds(uint256 base) internal {
        idBase = base;
        (wethId, usdcId, wbtcId, usdtId, bigId) = (base + 1, base + 2, base + 3, base + 4, base + 5);
    }

    /// Every market's current C (`cfg`) and their count, every version recorded (`vers`): a market listed since is at
    /// version 1, and each version made since was recorded when it was made (`_versioned`).
    function _cfgs() internal {
        nMarkets = book.marketCount();
        for (uint32 id = 1; id <= nMarkets; ++id) {
            MarketWord c = book.configOf(id);
            if (vers[id].length == 0) {
                require(c.version() == 1, "devnet: a market listed since is at version 1");
                vers[id].push(c);
            }
            require(MarketWord.unwrap(_last(id)) == MarketWord.unwrap(c), "devnet: every version of a market recorded");
            cfg[id] = c;
        }
    }

    /// The version `setMarketFee` or `setMarketMakerShare` of market `id` just made, recorded: the market's next
    /// version, its key K kept (OLO_INDEXING 1.1).
    function _versioned(uint32 id) internal {
        MarketWord c = book.configOf(id);
        MarketWord prev = _last(id);
        require(
            c.version() == prev.version() + 1 && _k(c) == _k(prev), "devnet: the market's next version, its key kept"
        );
        vers[id].push(c);
        cfg[id] = c;
    }

    /// The last version recorded of market `id`.
    function _last(uint32 id) internal view returns (MarketWord) {
        return vers[id][vers[id].length - 1];
    }

    /// `c`'s key K (C without its tag) as a word.
    function _k(MarketWord c) internal pure returns (uint256) {
        return MarketWord.unwrap(OloOps.key(c));
    }

    /// The owner `who` sets market `id`'s share: its next version.
    function _setShare(uint256 who, uint32 id, uint48 bps) internal {
        _as(who);
        book.setMarketMakerShare(id, bps);
        _versioned(id);
        require(cfg[id].makerBps() == bps, "devnet: the new version's share");
    }

    /// The owner `who` sets market `id`'s fee, warming `warm` positions of the new version: its next version.
    function _setFee(uint256 who, uint32 id, uint24 fee, uint64 warm) internal {
        _as(who);
        book.setMarketFee(id, fee, warm);
        _versioned(id);
        require(cfg[id].feePpm() == fee, "devnet: the new version's fee");
    }

    /// Every version of every market as JSON: `"versions": [[market 1's C at version 1, at 2, ...], ...]`.
    function _versionsJson() internal view returns (string memory s) {
        s = '"versions": [';
        for (uint32 id = 1; id <= nMarkets; ++id) {
            s = string.concat(s, id == 1 ? "\n    [" : ",\n    [");
            for (uint256 v; v < vers[id].length; ++v) {
                s = string.concat(s, v == 0 ? '"' : ', "', OloJson.hexOf(MarketWord.unwrap(vers[id][v]), 32), '"');
            }
            s = string.concat(s, "]");
        }
        s = string.concat(s, nMarkets == 0 ? "]" : "\n  ]");
    }

    function _deployContracts() internal {
        // the core's build only, the one devnet.sh checks and builds (OLO_ARTIFACTS is DeployOlo's, for real chains)
        _deployContracts(Artifacts.CORE_OUT, vm.envOr("ROUTER_ARTIFACT", string("")), Artifacts.SENTINEL_ART);
    }

    /// The book and its extension from the core's shipping build in `art`/ (Artifacts.requireBook), the mock tokens,
    /// and last the Broker's and FlipStrategy's factories of the book (this repo's shipping build, out-broker/:
    /// Artifacts.requireFactories). Every artifact is checked before anything is sent: the router's (`routerArt`,
    /// DeployOlo's form: a `.json` artifact, Artifacts.requireRouter; empty, devnet.sh's `none`: no router), which the
    /// scenario deploys after WETH's first listing (`_deployRouter`: the router reads WETH's registry id at its
    /// construction), and the sentinel's (`sentinelArt`, Artifacts.requireSentinel), which the scenario deploys last.
    function _deployContracts(string memory art, string memory routerArt, string memory sentinelArt) internal {
        (string memory bookArt, string memory extArt) = Artifacts.requireBook(art);
        if (bytes(routerArt).length != 0) Artifacts.requireRouter(routerArt);
        Artifacts.requireSentinel(sentinelArt);
        Artifacts.requireFactories();
        vm.startBroadcast(pk[D]); // deployCode creates one level down: a one-call broadcast would not reach it
        ext = vm.deployCode(extArt);
        book = IOloBook(vm.deployCode(bookArt, abi.encode(a[D], ext, uint256(DEVNET_FEE_FLOOR))));
        vm.stopBroadcast();
        _as(D);
        weth = new MockWETH();
        _as(D);
        usdc = new MockPermitERC20("USD Coin", "USDC", 6);
        _as(D);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        _as(D);
        usdt = new MockERC20("Tether USD", "USDT", 6);
        _as(D);
        big = new MockERC20("Big Supply", "BIG", 24);
        vm.startBroadcast(pk[D]);
        brokerFactory = vm.deployCode(Artifacts.BROKER_FACTORY_ART, abi.encode(address(book)));
        flipFactory = vm.deployCode(Artifacts.FLIP_FACTORY_ART, abi.encode(address(book), brokerFactory));
        vm.stopBroadcast();
        require(
            IBrokerModuleFactory(brokerFactory).book() == address(book)
                && IBrokerModuleFactory(flipFactory).book() == address(book),
            "devnet: the Broker's and FlipStrategy's factories of the book"
        );
    }

    /// The router from `routerArt` (none when empty), by the deployer, on a book that has listed WETH: the router reads
    /// WETH's registry id at its construction (WethNotListed before the first listing of a WETH market).
    function _deployRouter(string memory routerArt) internal {
        if (bytes(routerArt).length == 0) return;
        Artifacts.requireRouter(routerArt);
        vm.startBroadcast(pk[D]);
        router = vm.deployCode(routerArt, abi.encode(address(book), address(weth)));
        vm.stopBroadcast();
        require(
            IOloRouter(router).book() == address(book) && IOloRouter(router).weth() == address(weth),
            "router.book(), router.weth()"
        );
    }

    function _approveAll(uint256 who, address spender) internal {
        address[5] memory ts = [address(weth), address(usdc), address(wbtc), address(usdt), address(big)];
        for (uint256 t; t < 5; ++t) {
            _as(who);
            MockERC20(ts[t]).approve(spender, type(uint256).max);
        }
    }

    /// `data` sent to the book by `who` reverts with `err` (tried on a snapshot, never sent).
    function _refused(uint256 who, bytes memory data, bytes4 err, string memory what) internal {
        _refusedV(who, 0, data, err, what);
    }

    /// `data` sent to the book by `who` passes (tried on a snapshot, never sent).
    function _allowed(uint256 who, bytes memory data, string memory what) internal {
        uint256 snap = vm.snapshotState();
        vm.prank(a[who]);
        (bool ok,) = address(book).call(data);
        vm.revertToState(snap);
        require(ok, string.concat("devnet: allowed, ", what));
    }

    /// `_refused` sending `value` wei (a listing's fee).
    function _refusedV(uint256 who, uint256 value, bytes memory data, bytes4 err, string memory what) internal {
        _refusedAt(who, address(book), value, data, abi.encodePacked(err), what);
    }

    /// `data` sent to `to` by `who` with `value` wei reverts with exactly `err` (a selector and its arguments), tried
    /// on a snapshot and never sent.
    function _refusedAt(uint256 who, address to, uint256 value, bytes memory data, bytes memory err, string memory what)
        internal
    {
        uint256 snap = vm.snapshotState();
        vm.deal(a[who], a[who].balance + value);
        vm.prank(a[who]);
        (bool ok, bytes memory ret) = to.call{value: value}(data);
        vm.revertToState(snap);
        require(!ok && keccak256(ret) == keccak256(err), string.concat("devnet: refused, ", what));
    }

    /// C with its version field (bits 208-223) `version`.
    function _atVersion(uint256 c, uint256 version) internal pure returns (uint256) {
        return (c & ~(uint256(0xffff) << 208)) | (version << 208);
    }

    /// listMarketQuote's calldata, no warming, minQuote 1e6.
    function _listing(address base, address quote, uint24 fee, uint8 sigFigs) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookExt.listMarketQuote, (base, quote, fee, sigFigs, 1e6, 0));
    }

    function _unknown() internal pure returns (bytes4) {
        return IOloBookBase.UnknownMarket.selector;
    }

    function _noChange() internal pure returns (bytes4) {
        return IOloBookBase.NoChange.selector;
    }

    function _notOwner() internal pure returns (bytes4) {
        return bytes4(keccak256("NotOwner()"));
    }

    function _exists() internal pure returns (bytes4) {
        return IOloBookBase.MarketExists.selector;
    }

    function _as(uint256 who) internal {
        vm.broadcast(pk[who]);
    }

    function _ids(uint32 pos, uint256 tick) internal pure returns (bytes memory) {
        return OloOps.poolList(OloOps.poolEntry(pos, tick));
    }

    function _ids(uint32 p0, uint256 t0, uint32 p1, uint256 t1) internal pure returns (bytes memory) {
        return OloOps.poolList(bytes.concat(OloOps.poolEntry(p0, t0), OloOps.poolEntry(p1, t1)));
    }

    /// A batch group naming `who`'s sub-orders `mask` of `slot` at `ticks` (one per index; the unnamed left out).
    function _g(uint256 who, uint16 slot, uint8 mask, uint256[4] memory ticks) internal view returns (bytes memory) {
        return OloOps.slotGroup(a[who], slot, mask, ticks);
    }

    function _o(uint256 tick, uint256 amount) internal pure returns (uint256) {
        return OloOps.sub(tick, amount);
    }

    /// A sub-order's 61 bits as the book stores `amount` at `tick` (q 0 amounts here: units = amount).
    function _subWord(uint256 tick, uint256 amount) internal pure returns (uint256) {
        return tick | (amount << 31);
    }

    /// A multicall header with the words `c0` (index 0) and `c1` (1): each a market's key K (its current version at
    /// each op) or a version's C (OLO_INDEXING 3.2).
    function _hdr(MarketWord c0, MarketWord c1) internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(2), MarketWord.unwrap(c0), MarketWord.unwrap(c1));
    }

    // Every entry names its market by K and the version it fills, settles or rests in again by the tag its params
    // carry (OLO_INDEXING 1.1, 3): `c` is that version's C. A place and a takeThenRest's rest go to the current one.
    function _takeData(MarketWord c, bytes memory list, uint256 p) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.take, (OloOps.key(c), list, OloOps.tagW(c, p)));
    }

    function _cancelData(MarketWord c, uint256 p) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.cancel, (OloOps.key(c), OloOps.tagW(c, p)));
    }

    function _claimData(MarketWord c, uint256 p) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.claim, (OloOps.key(c), OloOps.tagW(c, p)));
    }

    function _modifyData(MarketWord c, uint256 p) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.modify, (OloOps.key(c), OloOps.tagW(c, p)));
    }

    function _mcData(uint8 settle, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.multicall, (settle, data));
    }

    /// A place under the market's key K (the current version); returns the position (the order id's low 32 bits).
    function _place(uint256 who, uint32 mid, bool bid, uint256 tick, uint256 amount, uint32 pos, uint8 flags)
        internal
        returns (uint32)
    {
        _as(who);
        (uint256 orderId,) = book.place(OloOps.key(cfg[mid]), OloOps.placeW(bid, tick, amount, pos, flags));
        return uint32(orderId);
    }

    /// A base-mode take of the current version's orders; returns the base filled.
    function _take(uint256 who, uint32 mid, bool buy, uint256 amount, uint8 mode, bytes memory list)
        internal
        returns (uint256 filled)
    {
        return _takeV(who, cfg[mid], buy, amount, mode, list);
    }

    /// A base-mode take of the orders of the version `c` names; returns the base filled.
    function _takeV(uint256 who, MarketWord c, bool buy, uint256 amount, uint8 mode, bytes memory list)
        internal
        returns (uint256 filled)
    {
        _as(who);
        (filled,) = book.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(buy, amount, mode)));
    }

    /// A take of params word `p` of the current version's orders; returns (base, quote).
    function _takeP(uint256 who, uint32 mid, uint256 p, bytes memory list) internal returns (uint256, uint256) {
        _as(who);
        return book.take(OloOps.key(cfg[mid]), list, OloOps.tagW(cfg[mid], p));
    }

    /// A takeThenRest filling the current version's orders, its rest there too; returns the base filled.
    function _rest(
        uint256 who,
        uint32 mid,
        bool buy,
        uint256 amount,
        uint256 limit,
        uint8 mode,
        uint32 pos,
        bytes memory list
    ) internal returns (uint256 filled) {
        MarketWord c = cfg[mid];
        (filled,) = _restW(who, OloOps.key(c), OloOps.tagW(c, OloOps.restW(buy, amount, limit, mode, pos)), list);
    }

    /// `takeThenRest(k, list, p)`: its fills in the version k and p's tag name, its rest in the current one (k must be
    /// K then); returns the base filled and the rest's order id (0 when nothing rests).
    function _restW(uint256 who, MarketWord k, uint256 p, bytes memory list)
        internal
        returns (uint256 filled, uint256 orderId)
    {
        _as(who);
        (filled,,, orderId) = book.takeThenRest(k, list, p);
    }

    function _claim(uint256 who, uint32 mid, uint32 pos, uint8 flags) internal {
        _claimV(who, cfg[mid], pos, flags);
    }

    function _claimV(uint256 who, MarketWord c, uint32 pos, uint8 flags) internal {
        _as(who);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, flags)));
    }

    function _cancel(uint256 who, uint32 mid, uint32 pos, uint8 flags) internal {
        _cancelV(who, cfg[mid], pos, flags);
    }

    function _cancelV(uint256 who, MarketWord c, uint32 pos, uint8 flags) internal {
        _as(who);
        book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, flags)));
    }

    function _modify(uint256 who, uint32 mid, uint32 pos, uint256 tick, uint256 amount, uint8 flags) internal {
        _as(who);
        book.modify(OloOps.key(cfg[mid]), OloOps.tagW(cfg[mid], OloOps.modifyW(pos, tick, amount, flags)));
    }

    /// manageBatchSubs with its params word and its two amount words (OLO_INDEXING 3), in the current version.
    function _mb(uint256 who, uint32 mid, uint256[3] memory w) internal {
        _mbV(who, cfg[mid], w);
    }

    /// manageBatchSubs naming the version `c` names (a post reads no tag: it rests in the current one).
    function _mbV(uint256 who, MarketWord c, uint256[3] memory w) internal {
        _as(who);
        (bool ok, bytes memory ret) =
            address(book).call(OloOps.batchCalldata(IOloBookCore.manageBatchSubs.selector, c, w));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function _mc(uint256 who, uint8 settle, bytes memory data) internal {
        _as(who);
        book.multicall(settle, data);
    }

    /// The open amount of the order in a position of the current version, base wei.
    function _open(uint32 mid, uint32 pos) internal view returns (uint256) {
        return _openV(cfg[mid], pos);
    }

    /// The open amount of the order in a position of the version `c` names, base wei.
    function _openV(MarketWord c, uint32 pos) internal view returns (uint256 open) {
        (, open,,,) = book.orderOf(c, pos);
    }

    function _slotOf(uint32 mid, uint256 who, uint16 slot) internal view returns (uint256, uint256) {
        return book.batchOf(cfg[mid], a[who], slot);
    }

    /// Requires sub-order `i` of `who`'s slot to rest at `tick` with `open` base wei open and `filled` filled unpaid
    /// (all 0: empty).
    function _subIs(uint32 mid, uint256 who, uint16 slot, uint256 i, uint256 tick, uint256 open, uint256 filled)
        internal
        view
    {
        (uint256 w, uint256 set) = _slotOf(mid, who, slot);
        bool ok =
            BatchView.tickOf(w, i) == tick && BatchView.openOf(w, i) == open && BatchView.filledOf(w, set, i) == filled;
        require(ok, string.concat("devnet: sub-order ", vm.toString(i), " of slot ", vm.toString(uint256(slot))));
    }

    /// `who`'s holdings of a token: its wallet and its book account.
    function _held(address who, uint256 id) internal view returns (uint256) {
        return MockERC20(book.tokenAddr(id)).balanceOf(who) + book.balanceOf(id, who);
    }

    function _write(uint256 fromBlock, uint256 endBlock, string memory extra) internal {
        address[] memory makers = new address[](4);
        address[] memory takers = new address[](3);
        uint256[] memory makerKeys = new uint256[](4);
        uint256[] memory takerKeys = new uint256[](3);
        for (uint256 i; i < 4; ++i) {
            makers[i] = a[M1 + i];
            makerKeys[i] = pk[M1 + i];
        }
        for (uint256 i; i < 3; ++i) {
            takers[i] = a[T1 + i];
            takerKeys[i] = pk[T1 + i];
        }
        OloJson.Deployment memory j;
        j.chainId = block.chainid;
        j.rpcUrl = vm.envOr("RPC_URL", string("http://127.0.0.1:8545"));
        j.book = address(book);
        j.ext = ext;
        j.router = router;
        j.routerCodeHash = router.codehash;
        j.weth = address(weth);
        j.multicall3 = OloJson.MULTICALL3.code.length != 0 ? OloJson.MULTICALL3 : address(0);
        j.startBlock = fromBlock;
        j.endBlock = endBlock;
        j.accounts = string.concat(
            '{ "deployer": ',
            OloJson.addr(a[D]),
            ', "makers": ',
            OloJson.addrs(makers),
            ', "takers": ',
            OloJson.addrs(takers),
            ', "owner": ',
            OloJson.addr(a[OWNER]),
            ', "admin": ',
            OloJson.addr(a[ADMIN]),
            " }"
        );
        j.privateKeys = string.concat(
            '{ "deployer": "',
            OloJson.hexOf(pk[D], 32),
            '", "makers": ',
            OloJson.keys(makerKeys),
            ', "takers": ',
            OloJson.keys(takerKeys),
            ', "owner": "',
            OloJson.hexOf(pk[OWNER], 32),
            '", "admin": "',
            OloJson.hexOf(pk[ADMIN], 32),
            '" }'
        );
        j.extra = extra;
        j.listedFees = new uint256[](7);
        uint24[7] memory listed = [uint24(300), 500, 50, 1_000, 30, 0, 600]; // the fees the devnet lists at
        for (uint256 i; i < listed.length; ++i) {
            j.listedFees[i] = listed[i];
        }
        OloJson.write(_out(), j);
    }
}
