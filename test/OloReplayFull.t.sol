// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {OloBase, NopPolicy} from "./OloBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloIndexer} from "../script/olo/OloIndexer.sol";
import {OloBook} from "olobook/src/OloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {BatchView} from "olobook/test/BatchView.sol";
import {IOloFlashCallback} from "olobook/src/interfaces/IOloFlashCallback.sol";
import {OloListings} from "olobook/src/interfaces/OloListings.sol";
import {Artifacts} from "../script/olo/Artifacts.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";

using MarketLib for MarketWord;

/// An owner that is a contract: the calls its deployer gives it, made in one transaction, in order (a revert reverts
/// them all).
contract OwnerBatch {
    address internal immutable admin = msg.sender;

    function run(address target, bytes[] calldata calls) external {
        require(msg.sender == admin, "OwnerBatch: its deployer's calls");
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = target.call(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }
}

/// OloReplay.t.sol's idea over the whole of docs/OLO_INDEXING.md 5: the logs alone, applied call by call by the
/// reference indexer (script/olo/OloIndexer.sol), rebuild every position word, both words of every batch slot and
/// every fee pot (5.5), which it then compares with `orderWord`, `orderOf`, `batchOf`, the raw slots and
/// `balanceOf(tokenId, address(0))`; it keeps each order's history (5.3), each order's queue ordinal (7) and the native
/// listing fees (the book's ETH balance). After every call the indexer's flows (what 5.4 says each actor is owed or
/// pays, with 5.6's rounding) are compared with what the call moved in each actor's wallet and book account, so every
/// rounding is checked to the wei. Four markets: the fixture's (6/6 decimals, P = 1 at T, the bottom of decade 38, so
/// its bids fill in decade 37 and its asks in 38), the same pair at 300 ppm and minQuote 1,000 (a multicall's second
/// market), WETH (18 decimals) at $2,500 at minQuote 0 (orders of q 8-10, and q 0 ones beside them), and the fixture's
/// base priced in a 24-decimal token at decade 56 (the exact branch of a take's quote, minQuote 1e18). Every call names
/// its market by its key K and the version it acts in by the tag its params carry (`c`, `c2`, `cw` and `cb` follow
/// each market's current version; an older version's C is kept where its orders rest). A scenario that takes every
/// call path of 4.3 the indexer counts (a fills segment past 65,535 bytes, 4.4, and two versions in one transaction
/// have their own tests): share and fee versions, the older-version matrix (its orders fill at its fee, cancel and
/// claim, a stream's CANCEL and CLAIM under its C, the move under [older C, K], a takeThenRest filling it and resting
/// in the current version; every rest refused), multicall headers that are a K, base- and quote-mode takes with FOK,
/// section 7's queue cases, the left-over bases of emptied sub-orders (2), the executable amounts of 6 (the doc's
/// worked table, to the wei), each fee setter's step of at most 10,000 ppm, TooManyVersions on a snapshot, a book born
/// with a global fee floor, several versions in one transaction by an owner contract, and fuzzes over random
/// operations by three makers and the taker (a third of the time in an older version, half the multicall headers a K)
/// and over one maker's slots. The subclasses below run it all at 5, 4 and 3 significant figures, every maker tick on
/// the spacing S (T +- k x S).
contract OloReplayFullTest is OloBase, OloIndexer {
    address constant FEE = address(0xFEE);
    address constant OTHER = address(0x07E4); // a withdrawTo's wallet
    address constant NEXT_OWNER = address(0x0E);
    /// WETH at $2,500 a whole token on a 6-decimal quote: P = 2.5e-9 quote wei a WETH wei, decade 29.
    uint256 constant TW = 26_250_000;
    /// The fixture's base at one 24-decimal token a whole base token: P = 1e18, decade 56.
    uint256 constant TB = 50_400_000;

    /// The markets' significant figures.
    function _sigFigs() internal pure virtual returns (uint8) {
        return PriceGrid.MAX_SIG_FIGS;
    }

    uint256 S; // the maker tick spacing

    MockERC20 weth; // 18 decimals
    MockERC20 big; // 24 decimals
    // each market's current C (`_refresh` after every fee or share change)
    MarketWord c2; // the fixture's pair at 300 ppm, minQuote 1,000, positions 0-15 of version 1 warmed
    MarketWord cw; // weth/quote at 300 ppm, minQuote 0, positions 0-7 of version 1 warmed
    MarketWord cb; // base/big at 100 ppm, minQuote 1e18
    uint32 m2;
    uint32 mw;
    uint32 mb;
    uint256 wethId;
    uint256 bigId;

    /// The fuzz's older versions, every market's: each C a fee or share change left behind.
    MarketWord[] olderC;

    // the flows check: every watched actor's holdings (wallet + book account) of each token before the call
    address[] watched;
    mapping(address => mapping(uint256 => uint256)) held;
    bool checking;

    // ------------------------------------------------------------------ setup

    /// The book and its markets, deployed while the logs record, so the indexer sees everything from the
    /// constructor's two logs (FeeRecipientSet, then GlobalFeeFloorSet) on.
    function _setUpRecorded() internal {
        vm.recordLogs();
        _deployWith(_sigFigs());
        S = _spacing();
        _ixSeedOwner(address(this));
        _ixSeedTokens(baseId - 1); // the registry's start (OLO_HIGH_IDS: near 2^32)
        m2 = book.listMarketQuote(address(base), address(quote), 300, _sigFigs(), 1_000, 16);
        c2 = book.configOf(m2);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        big = new MockERC20("Big", "BIG", 24);
        mw = book.listMarketQuote(address(weth), address(quote), 300, _sigFigs(), 0, 8);
        cw = book.configOf(mw);
        mb = book.listMarketQuote(address(base), address(big), 100, _sigFigs(), 1e18, 0);
        cb = book.configOf(mb);
        wethId = book.tokenId(address(weth));
        bigId = book.tokenId(address(big));
        _fundMore(taker);
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        watched.push(taker);
        watched.push(address(this));
        watched.push(FEE);
        watched.push(OTHER);
        _flush();
    }

    /// WETH and BIG for `a`: in the wallet, approved, and deposited.
    function _fundMore(address a) internal {
        weth.mint(a, 1e30);
        big.mint(a, 1e40);
        vm.startPrank(a);
        weth.approve(address(book), type(uint256).max);
        big.approve(address(book), type(uint256).max);
        book.deposit(address(weth), 1e27);
        book.deposit(address(big), 1e36);
        vm.stopPrank();
    }

    /// A fresh maker funded in the four tokens, watched by the flows check.
    function _subMaker() internal returns (address a) {
        a = _maker();
        _fundMore(a);
        watched.push(a);
        _flush();
    }

    /// Logs of calls the test made outside `_do` (funding, deposits): applied unchecked.
    function _flush() internal {
        _ixApplyLogs(address(book), vm.getRecordedLogs());
    }

    /// Each market's current C, after a fee or share change made its next version.
    function _refresh() internal {
        c = book.configOf(m);
        c2 = book.configOf(m2);
        cw = book.configOf(mw);
        cb = book.configOf(mb);
    }

    // ------------------------------------------------------------------ the flows check

    function _held(address a, uint256 id) internal view returns (uint256) {
        return MockERC20(book.tokenAddr(id)).balanceOf(a) + book.balanceOf(id, a);
    }

    function _snap() internal {
        for (uint256 i; i < watched.length; ++i) {
            for (uint256 id = baseId; id <= book.tokenCount(); ++id) {
                held[watched[i]][id] = _held(watched[i], id);
            }
        }
    }

    /// 5.4 and 1.2 to the wei: what the indexer says the call moved for each watched actor is what it moved.
    function _ixOnTx(uint256) internal view override {
        if (!checking) return;
        for (uint256 i; i < watched.length; ++i) {
            address a = watched[i];
            for (uint256 id = baseId; id <= book.tokenCount(); ++id) {
                int256 moved = int256(_held(a, id)) - int256(held[a][id]);
                assertEq(moved, _ixFlowOf(a, id), "5.4: what the call moved for an actor (wallet and account)");
            }
        }
    }

    /// Calls the book as `who`; if it succeeded, applies its logs and checks their flows. A reverted call's logs
    /// are dropped: forge's recorder keeps what a call logged before it reverted, no chain does.
    function _do(address who, bytes memory data) internal returns (bool ok) {
        _flush();
        _snap();
        vm.prank(who);
        (ok,) = address(book).call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) return false;
        checking = true;
        _ixApplyLogs(address(book), logs);
        checking = false;
    }

    function _must(address who, bytes memory data) internal {
        _mustPay(who, 0, data);
    }

    /// `_must` sending `value` wei (a listing's fee).
    function _mustPay(address who, uint256 value, bytes memory data) internal {
        _flush();
        vm.deal(who, who.balance + value);
        _snap();
        vm.prank(who);
        (bool ok, bytes memory ret) = address(book).call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
    }

    /// A takeThenRest by the taker from its wallet that fills and rests: the fills and the rest's escrow are one pull
    /// (one `transferFrom`, of the token the take pays), then `_mustPay`'s checks.
    function _restByWallet(MarketWord cc, uint256 params, bytes memory list) internal {
        _flush();
        _snap();
        vm.startStateDiffRecording();
        vm.prank(taker);
        book.takeThenRest(OloOps.key(cc), list, OloOps.tagW(cc, params));
        Vm.AccountAccess[] memory calls = vm.stopAndReturnStateDiff();
        uint256 pulls;
        for (uint256 i; i < calls.length; ++i) {
            if (
                calls[i].kind == VmSafe.AccountAccessKind.Call
                    && bytes4(calls[i].data) == MockERC20.transferFrom.selector
            ) {
                pulls++;
            }
        }
        assertEq(pulls, 1, "the fills and the rest's escrow: one pull");
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
    }

    // ------------------------------------------------------------------ calls
    // Every call names the market by its key K (`OloOps.key(cc)`) and, but a place, the version it acts in by the
    // tag of `cc` in its params' bits 206-255 (`OloOps.tagW`): a place rests in the market's current version whatever
    // version `cc` is.

    function _placeData(MarketWord cc, uint256 params) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.place, (OloOps.key(cc), params));
    }

    function _takeData(MarketWord cc, uint256 params, bytes memory list) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.take, (OloOps.key(cc), list, OloOps.tagW(cc, params)));
    }

    /// A takeThenRest filling version `cc` (its tag), resting in the current one (K).
    function _restData(MarketWord cc, uint256 params, bytes memory list) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.takeThenRest, (OloOps.key(cc), list, OloOps.tagW(cc, params)));
    }

    function _cancelData(MarketWord cc, uint32 pos, uint8 flags) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.cancel, (OloOps.key(cc), OloOps.tagW(cc, OloOps.posW(pos, flags))));
    }

    function _claimData(MarketWord cc, uint32 pos, uint8 flags) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.claim, (OloOps.key(cc), OloOps.tagW(cc, OloOps.posW(pos, flags))));
    }

    function _modifyData(MarketWord cc, uint256 params) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloBookCore.modify, (OloOps.key(cc), OloOps.tagW(cc, params)));
    }

    function _place(address a, MarketWord cc, bool bid, uint256 tick, uint256 amount, uint32 pos, uint8 flags)
        internal
    {
        _must(a, _placeData(cc, OloOps.placeW(bid, tick, amount, pos, flags)));
    }

    function _take(MarketWord cc, bool buy, uint256 amount, uint8 mode, bytes memory list) internal {
        _must(taker, _takeData(cc, OloOps.takeW(buy, amount, mode), list));
    }

    /// A take returning its (baseAmount, quoteAmount).
    function _taken(MarketWord cc, uint256 params, bytes memory list) internal returns (uint256 b, uint256 q) {
        _flush();
        _snap();
        vm.prank(taker);
        (b, q) = book.take(OloOps.key(cc), list, OloOps.tagW(cc, params));
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
    }

    /// A takeThenRest by the taker returning what rested and its order id.
    function _rested(MarketWord cc, uint256 params, bytes memory list) internal returns (uint256 rested, uint256 id) {
        _flush();
        _snap();
        vm.prank(taker);
        (,, rested, id) = book.takeThenRest(OloOps.key(cc), list, OloOps.tagW(cc, params));
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
    }

    function _claim(address a, MarketWord cc, uint32 pos, uint8 flags) internal {
        _must(a, _claimData(cc, pos, flags));
    }

    function _cancel(address a, MarketWord cc, uint32 pos, uint8 flags) internal {
        _must(a, _cancelData(cc, pos, flags));
    }

    function _modify(address a, MarketWord cc, uint32 pos, uint256 tick, uint256 amount, uint8 flags) internal {
        _must(a, _modifyData(cc, OloOps.modifyW(pos, tick, amount, flags)));
    }

    /// manageBatchSubs with its params word and its two amount words (OLO_INDEXING 3): K, the params with `cc`'s tag
    /// (a post's with none: it rests in the current version).
    function _mb(address a, MarketWord cc, uint256[3] memory w) internal {
        _must(a, OloOps.batchCalldata(IOloBookCore.manageBatchSubs.selector, cc, w));
    }

    function _mbData(MarketWord cc, uint256[3] memory w) internal pure returns (bytes memory) {
        return OloOps.batchCalldata(IOloBookCore.manageBatchSubs.selector, cc, w);
    }

    /// manageBatchSubs with `k` sent as the market word and the params as `w` holds them (no tag added).
    function _mbRaw(MarketWord k, uint256[3] memory w) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IOloBookCore.manageBatchSubs.selector, k, w[0], OloOps.wordsOf(w));
    }

    function _o(uint256 tick, uint256 amount) internal pure returns (uint256) {
        return OloOps.sub(tick, amount);
    }

    function _ids(uint32 p0, uint256 t0) internal pure returns (bytes memory) {
        return OloOps.poolList(OloOps.poolEntry(p0, t0));
    }

    function _ids(uint32 p0, uint256 t0, uint32 p1, uint256 t1) internal pure returns (bytes memory) {
        return OloOps.poolList(bytes.concat(OloOps.poolEntry(p0, t0), OloOps.poolEntry(p1, t1)));
    }

    /// A kind 1 segment of one group: `maker`'s sub-orders `mask` of `slot` at `ticks` (one per index).
    function _group(address maker, uint16 slot, uint8 mask, uint256[4] memory ticks)
        internal
        pure
        returns (bytes memory)
    {
        return OloOps.batchList(OloOps.slotGroup(maker, slot, mask, ticks));
    }

    /// A multicall header with words `ca` (index 0) and `cb_` (1), each a K (the market's current version) or a
    /// version's C.
    function _hdr(MarketWord ca, MarketWord cb_) internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(2), MarketWord.unwrap(ca), MarketWord.unwrap(cb_));
    }

    /// Whether `x` and `y` are words of one market (any of its versions, or its K).
    function _is(MarketWord x, MarketWord y) internal pure returns (bool) {
        return x.marketId() == y.marketId();
    }

    /// The open amount of the order in a position, base wei (`orderOf`).
    function _open(MarketWord cc, uint32 pos) internal view returns (uint256 open) {
        (, open,,,) = book.orderOf(cc, pos);
    }

    /// A slot's main word.
    function _slotWord(MarketWord cc, address z, uint16 sl) internal view returns (uint256 w) {
        (w,) = book.batchOf(cc, z, sl);
    }

    // ------------------------------------------------------------------ the scenario

    /// Whether the scenario at these significant figures takes path `i`: every path of the book but a fills segment
    /// past 65,535 bytes (`test_replay_fills_long`) and two versions in one transaction (an owner contract's,
    /// `test_replay_versions_in_one_transaction`), the spaced-market ones only below 6 figures (then every market is
    /// spaced); none of the router's (no router here).
    function _takes(uint256 i) internal view returns (bool) {
        if (i >= N_BOOK_PATHS || i == P_FILLS_LONG || i == P_VERSIONS_TX) return false;
        return S != 1 || i < P_SPACED_PLACE || i > P_SPACED_REST;
    }

    function test_replay_full_scenario() public {
        _setUpRecorded();
        address a = _subMaker();
        address b = _subMaker();
        address z = _subMaker();
        // a share change each: the markets' version 2, where the orders below rest (version 1 keeps only the
        // listings' warmed positions)
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 6_000)));
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m2, 3_000)));
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (mw, 7_500)));
        _refresh();
        _pool(a, b);
        _modes(a, b);
        _streams(a, b);
        _batches(z);
        _units(a, b, z);
        _decade56(a, b);
        _kept(z);
        _levels();
        _versions(a, b);
        _admin();
        _ixVerify();
        for (uint256 i; i < N_PATHS; ++i) {
            if (_takes(i)) assertGt(ixPath[i], 0, string.concat("a call path the scenario takes: ", _ixPathName(i)));
            else assertEq(ixPath[i], 0, _ixPathName(i));
        }
        assertGe(ixStreams, 3, "multicall streams replayed");
        (uint256[6] memory pool, uint256[6] memory bat) = _ixStatusCounts();
        assertGt(pool[CLAIMED_] * pool[CANCELLED_] * pool[OPEN] * pool[PARTIALLY_FILLED], 0, "5.3: pool statuses");
        assertGt(bat[SETTLED] * bat[CANCELLED_] * bat[OPEN] * bat[PARTIALLY_FILLED], 0, "5.3: batch statuses");
        _solvent();
        assertGe(weth.balanceOf(address(book)), _pot(weth), "weth solvent");
        assertGe(big.balanceOf(address(book)), _pot(big), "big solvent");
        assertEq(address(book).balance, 0, "the listing fees collected");
    }

    /// Pool orders on the fixture market: places (probing, wallet-funded, auto-funded, a never-written position),
    /// takes both ways and in wallet mode, claims, cancels and modifies with and without fills and of fully filled
    /// orders, takeThenRest (resting after fills by account and by wallet, resting with nothing filled, its order id
    /// the current version's tag above its position), withdrawals and a public warmPool.
    function _pool(address a, address b) internal {
        _place(a, c, false, T + 1 * S, 10 * LOT, 0, 0);
        _place(b, c, false, T + 2 * S, 10 * LOT, 0, 0x20); // 0 busy: lands on 1
        assertEq(_open(c, 1), 10 * LOT, "probed to 1");
        _place(a, c, true, T - 1 * S, 10 * LOT, 2, 0);
        _place(b, c, true, T - 2 * S, 6 * LOT, 3, 0x02); // the escrow from the wallet
        _take(c, true, 15 * LOT, 0, _ids(0, T + 1 * S, 1, T + 2 * S)); // 0 in full, 1 part
        _claim(a, c, 0, 0); // fully filled: dead
        _take(c, false, 4 * LOT, 1, _ids(2, T - 1 * S)); // wallet mode
        _claim(a, c, 2, 0x02); // part filled: keeps resting
        _take(c, false, 2 * LOT, 0, _ids(2, T - 1 * S));
        _cancel(a, c, 2, 0); // with fills: Claimed, Cancelled
        _modify(b, c, 3, T - 3 * S, 8 * LOT, 0x06); // no fills
        _take(c, false, 3 * LOT, 0, _ids(3, T - 3 * S));
        _modify(b, c, 3, T - 4 * S, 6 * LOT, 0); // with fills
        _take(c, false, 6 * LOT, 0, _ids(3, T - 4 * S));
        _modify(b, c, 3, T - 5 * S, 4 * LOT, 0); // fully filled: Claimed with nothing open, Modified
        _take(c, true, 5 * LOT, 0, _ids(1, T + 2 * S));
        _cancel(b, c, 1, 0); // fully filled: Claimed with nothing open, Cancelled with 0
        _cancel(b, c, 3, 0x04); // no fills
        _place(a, c, false, T + 2 * S, 5 * LOT, 4, 0);
        (uint256 rested, uint256 id) = _rested(c, OloOps.restW(true, 8 * LOT, T + 3 * S, 0, 5), _ids(4, T + 2 * S));
        assertEq(rested, 3 * LOT, "the rest");
        assertEq(id, _orderId(c, 5), "its order id: the version's tag above position 5");
        assertEq(_open(c, 5), 3 * LOT);
        _place(a, c, false, T + 2 * S, 5 * LOT, 7, 0);
        _restByWallet(c, OloOps.restW(true, 8 * LOT, T + 3 * S, 0x01, 8), _ids(7, T + 2 * S));
        assertEq(_open(c, 8), 3 * LOT, "the rest of a wallet takeThenRest");
        _must(taker, _restData(c, OloOps.restW(false, 4 * LOT, T + 9 * S, 0x01, 6), ""));
        assertEq(_open(c, 6), 4 * LOT, "a rest with nothing filled");
        _place(a, c, false, T + 7 * S, 3 * LOT, 1_000_000, 0); // a never-written position
        _must(a, abi.encodeCall(book.withdraw, (address(quote), 0)));
        _must(b, abi.encodeCall(book.withdrawTo, (address(base), 1e6, OTHER)));
        _must(taker, abi.encodeCall(book.warmPool, (m, 100, 4)));
    }

    /// Base- and quote-mode takes, FOK, the residual (6): asks and bids of 5e12 (q 4: a unit is 1e4 base wei), a
    /// crossed ask below T so a buy fills in decades 37 and 38, an order of q 2 and one of q 0 after it (an absorber),
    /// a quote-mode buy and sell, and FOK with a tolerance that passes.
    function _modes(address a, address b) internal {
        _place(a, c, false, T + 11 * S, 5e12, 11, 0);
        _place(b, c, true, T - 11 * S, 5e12, 12, 0);
        _place(b, c, false, T - 8 * S, 2 * LOT, 13, 0); // an ask in decade 37
        // base mode, 1,111,000 not executable: 1,110,000 fills, the 1,000 left within maxLeft
        _must(taker, _takeData(c, OloOps.fokW(false, 1_111_000, 0, 1_000), _ids(12, T - 11 * S)));
        // a buy over two decades: 2 LOT at T - 8S, then whole units at T + 11S
        _take(c, true, 3 * LOT + 12_345, 0, _ids(13, T - 8 * S, 11, T + 11 * S));
        // quote mode: a buy with 1,111,000 quote wei, a wallet-mode sell for at most 1,111,000, a FOK quote-mode buy
        _must(taker, _takeData(c, OloOps.quoteW(true, 1_111_000, 0), _ids(11, T + 11 * S)));
        _must(taker, _takeData(c, OloOps.quoteW(false, 1_111_000, 1), _ids(12, T - 11 * S)));
        _must(taker, _takeData(c, OloOps.takeW(true, 2_222_000, OloOps.QUOTE | OloOps.FOK, 1e5), _ids(11, T + 11 * S)));
        // q 2 then q 0: 12,345,678,901 stores 12,345,678,900 (q 2); a buy of 1,234,567,891 fills 12,345,678 units of
        // 100 there and the last 91 wei at the q 0 ask
        _place(a, c, false, T + 6 * S, 12_345_678_901, 9, 0);
        _place(b, c, false, T + 7 * S, 1_000, 10, 0);
        (uint256 got,) = _taken(c, OloOps.takeW(true, 1_234_567_891, 0), _ids(9, T + 6 * S, 10, T + 7 * S));
        assertEq(got, 1_234_567_891, "the absorber takes the residual");
    }

    /// Orders of q > 0 on WETH/quote (minQuote 0): 1.234567891234567891e18 stores 1.23456789e18 (q 10), a bid of 1e19
    /// (q 10, 1e9 units) and a q 0 bid beside it; a sell of 1.234567890123456789e18 fills 123,456,789 units of 1e10
    /// and its residual at the q 0 bid; quote-mode takes there; a slot of q > 0 sub-orders, its take and claim.
    function _units(address a, address b, address z) internal {
        _place(a, cw, false, TW + S, 1_234_567_891_234_567_891, 0, 0);
        assertEq(_open(cw, 0), 1_234_567_890_000_000_000, "stored: units x 10^q");
        _place(b, cw, true, TW - S, 1e19, 1, 0);
        _place(b, cw, true, TW - 2 * S, 5e8, 2, 0); // q 0, worth a quote wei or so: minQuote 0 takes it
        (uint256 sold,) = _taken(cw, OloOps.takeW(false, 1_234_567_890_123_456_789, 0), _ids(1, TW - S, 2, TW - 2 * S));
        assertEq(sold, 1_234_567_890_123_456_789, "q 10 then q 0");
        _take(cw, true, 1e18, 0, _ids(0, TW + S));
        _must(taker, _takeData(cw, OloOps.quoteW(true, 777_777_777, 0), _ids(0, TW + S)));
        _must(taker, _takeData(cw, OloOps.quoteW(false, 333_333_333, 0), _ids(1, TW - S)));
        _claim(b, cw, 1, 0);
        uint256[4] memory o = [_o(TW + 2 * S, 3e18), _o(TW + 3 * S, 7e17), _o(TW + 4 * S, 123_456_789_012_345_678), 0];
        _mb(z, cw, OloOps.batchW(OloOps.POST, false, 0, 0, 0, o));
        _take(cw, true, 3.5e18, 0, _group(z, 0, 0x7, [TW + 2 * S, TW + 3 * S, TW + 4 * S, 0]));
        _mb(z, cw, OloOps.maskW(OloOps.CLAIM, 0, 0, 0));
        _mb(z, cw, OloOps.maskW(OloOps.CANCEL, 0, 0x02, 0xf));
    }

    /// The fixture's base priced in a 24-decimal token (decade 56: a take's quote is its exact sum, no rounding):
    /// a place, a buy, a claim, a bid and a quote-mode sell.
    function _decade56(address a, address b) internal {
        _place(a, cb, false, TB + S, 1_000_000, 0, 0);
        _take(cb, true, 400_000, 0, _ids(0, TB + S));
        _claim(a, cb, 0, 0);
        _place(b, cb, true, TB - S, 2_000_000, 1, 0);
        _must(taker, _takeData(cb, OloOps.quoteW(false, 1e24, 0), _ids(1, TB - S)));
    }

    /// Multicall streams over two markets with every op: PLACE in both markets, a probing PLACE logged where it
    /// landed and one with probe bits on a free position (it lands there), DEPOSIT, WITHDRAW, CLAIM and CANCEL with
    /// fills, a CANCEL with none, a PLACE whose amount stores fewer wei (toUnits), a MODIFY in a stream and a MODIFY of
    /// a fully filled order. Between the first two streams c2's share makes its next version: the second names c2's
    /// orders by their version's C (CLAIM, CANCEL) and places under c2's K (its current version), the move of 3.2, and
    /// the third names the fixture market by its K. Then TAKE ops leading two streams: a take and a PLACE, a take with
    /// REST and a CANCEL.
    function _streams(address a, address b) internal {
        bytes memory ops = bytes.concat(
            OloOps.place(1, T + 20 * S, false, 10 * LOT, 50),
            OloOps.placeProbe(1, T + 21 * S, false, 10 * LOT, 50, 3), // lands 51, logged as 51
            OloOps.place(0, T + 22 * S, false, 10 * LOT, 52), // the fixture market's position 52
            OloOps.place(1, T - 20 * S, true, 10 * LOT, 53),
            OloOps.place(1, T - 21 * S, true, 1_073_741_829, 54), // stores 1,073,741,820 (q 1)
            OloOps.deposit(quoteId, 1e6),
            OloOps.withdraw(baseId, 1e6)
        );
        _must(a, abi.encodeCall(book.multicall, (0, bytes.concat(_hdr(c, c2), ops))));
        assertEq(_open(c2, 54), 1_073_741_820, "toUnits of a PLACE's amount");
        _take(c2, true, 15 * LOT, 0, _ids(50, T + 20 * S, 51, T + 21 * S));
        _take(c, true, 4 * LOT, 0, _ids(52, T + 22 * S));
        _take(c2, false, 10 * LOT, 0, _ids(53, T - 20 * S));
        MarketWord before = c2;
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m2, 7_000)));
        _refresh();
        // header [c, c2's version before (its C), c2's K]: settles there, places in the current version
        bytes memory hdr = abi.encodePacked(uint8(3), c, before, OloOps.key(c2));
        ops = bytes.concat(
            OloOps.claim(1, 50), // fully filled
            OloOps.cancel(1, 51), // part filled
            OloOps.claim(1, 53), // a fully filled bid
            OloOps.cancel(0, 52), // part filled
            OloOps.cancel(1, 54), // no fills
            OloOps.place(2, T + 30 * S, false, 3 * LOT, 60),
            OloOps.placeProbe(2, T + 31 * S, false, 3 * LOT, 61, 2), // probe bits on a free position: lands there
            OloOps.modify(2, 60, T + 25 * S, 8 * LOT)
        );
        _must(a, abi.encodeCall(book.multicall, (0x02, bytes.concat(hdr, ops))));
        assertEq(_open(c2, 60), 8 * LOT, "placed and modified in c2's current version");
        assertEq(_open(before, 54), 0, "cancelled in the version before");
        _place(b, c, true, T - 30 * S, 7 * LOT, 70, 0);
        _take(c, false, 7 * LOT, 0, _ids(70, T - 30 * S));
        hdr = _hdr(OloOps.key(c), cw);
        _must(b, abi.encodeCall(book.multicall, (0, bytes.concat(hdr, OloOps.modify(0, 70, T - 31 * S, 5 * LOT)))));
        assertEq(_open(c, 70), 5 * LOT, "a fully filled order modified in a stream");
        // TAKE ops lead a stream (v1-core 8ae05c4): their Take (and a REST's Placed) logged first, then the Ops event
        // holding the whole stream. [TAKE, PLACE]: b buys 2 of a's ask at 60 and rests a bid
        hdr = abi.encodePacked(uint8(1), OloOps.key(c2));
        ops = bytes.concat(
            OloOps.takeOp(0, true, 0, 2 * LOT, 0, _ids(60, T + 25 * S)), OloOps.place(0, T - 40 * S, true, LOT, 80)
        );
        _must(b, abi.encodeCall(book.multicall, (0x02, bytes.concat(hdr, ops))));
        assertEq(_open(c2, 60), 6 * LOT, "a TAKE, then a PLACE");
        // [TAKE with REST, CANCEL]: the cancel's refund nets with the take; what the list leaves rests at the limit
        ops = bytes.concat(
            OloOps.takeRestOp(0, true, 0, 8 * LOT, T + 25 * S, 81, _ids(60, T + 25 * S)), OloOps.cancel(0, 80)
        );
        _must(b, abi.encodeCall(book.multicall, (0x02, bytes.concat(hdr, ops))));
        assertEq(_open(c2, 60), 0, "the ask taken");
        assertEq(_open(c2, 81), 2 * LOT, "the REST");
        assertEq(_open(c2, 80), 0, "the bid cancelled");
    }

    /// A header may name more than its ops use: the book reads a header word only when an op names it, so a C nobody
    /// listed (a listed market's C, its tag included, with an id nobody was assigned) and a K no market has pass on
    /// chain, and the indexer replays the stream as the chain ran it; a stream of the header alone is valid too, and so
    /// is a DEPOSIT-only stream under that K. An op naming the K switches to it: UnknownMarket.
    function test_replay_header_names_more_than_the_ops_use() public {
        _setUpRecorded();
        address a = _subMaker();
        uint256 unlisted = (MarketWord.unwrap(c2) & ((1 << 224) - 1)) | (uint256(999) << 224);
        uint256 noKey = (MarketWord.unwrap(OloOps.key(c2)) & ((1 << 224) - 1)) | (uint256(999) << 224);
        (uint16 bps, bool listed, bool active) = book.makerShareOf(MarketWord.wrap(unlisted));
        assertTrue(bps == 0 && !listed && !active, "c2's C with another id: no market");
        (bps, listed, active) = book.makerShareOf(MarketWord.wrap(noKey));
        assertTrue(bps == 0 && !listed && !active, "c2's K with another id: no market");
        assertEq(MarketWord.unwrap(book.configOf(999)), 0);
        bytes memory hdr = abi.encodePacked(uint8(3), MarketWord.unwrap(c), unlisted, noKey);
        bytes memory ops = bytes.concat(OloOps.place(0, T + 5 * S, false, 5 * LOT, 40), OloOps.deposit(quoteId, 1e6));
        _must(a, abi.encodeCall(book.multicall, (0, bytes.concat(hdr, ops))));
        assertEq(_open(c, 40), 5 * LOT, "placed");
        _must(a, abi.encodeCall(book.multicall, (0, hdr)));
        hdr = abi.encodePacked(uint8(1), noKey);
        _must(a, abi.encodeCall(book.multicall, (0, bytes.concat(hdr, OloOps.deposit(quoteId, 1e6)))));
        bytes memory switched = abi.encodeCall(book.multicall, (0, bytes.concat(hdr, OloOps.cancel(0, 40))));
        _refusedBy(a, switched, IOloBookBase.UnknownMarket.selector);
        assertEq(ixStreams, 3);
        _ixVerify();
    }

    /// Batch slots on the fixture market: posts into never-written slots (asks, bids from the wallet), a take of
    /// several sub-orders of one slot with a partial fill, a sub-order filled again, a modify of a sub-order with
    /// fills leaving others unnamed, one of an empty index, a claim (a fully filled sub-order emptied, its base left
    /// over; a part filled one kept), a modify resting the emptied index again at its left-over base (the settlement
    /// word unchanged there), cancels of some and of all, replaces with fills and flipping the side, a post into a used
    /// slot, a replace into a never-written slot and a take mixing a pool and a slot segment; then a share change, the
    /// market's next version: slot 5 replaced there (a post: the number is empty in that version) while it rests on in
    /// the version before, where it is claimed (at that version's share) and cancelled by its tag.
    function _batches(address z) internal {
        _mb(z, c, OloOps.ladderW(OloOps.POST, false, 3, 0, T + 40 * S, 10 * LOT, 4, S));
        _mb(z, c, OloOps.ladderW(OloOps.POST, true, 4, 0x02, T - 40 * S, 10 * LOT, 3, S));
        _take(c, true, 25 * LOT, 0, _group(z, 3, 0xf, [T + 40 * S, T + 41 * S, T + 42 * S, T + 43 * S])); // 10, 10, 5
        _take(c, true, 2 * LOT, 0, _group(z, 3, 0x4, [uint256(0), 0, T + 42 * S, 0])); // index 2 again
        _take(c, false, 15 * LOT, 1, _group(z, 4, 0x3, [T - 40 * S, T - 41 * S, 0, 0])); // 10, 5, wallet mode
        // index 1 (fully filled) rested again, index 3 resized; 0 and 2 unnamed
        _mb(
            z,
            c,
            OloOps.batchW(
                OloOps.MODIFY, false, 3, 0, 0xa, [uint256(0), _o(T + 44 * S, 10 * LOT), 0, _o(T + 43 * S, 6 * LOT)]
            )
        );
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, true, 4, 0x02, 0x8, [uint256(0), 0, 0, _o(T - 45 * S, 4 * LOT)])); // empty
        _mb(z, c, OloOps.maskW(OloOps.CLAIM, 3, 0, 0)); // index 0 emptied, index 2 (3 open) kept
        (uint256 w, uint256 set) = book.batchOf(c, z, 3);
        assertEq(BatchView.openOf(w, 2), 3 * LOT, "kept");
        assertEq(BatchView.tickOf(w, 0), 0, "emptied");
        assertEq(BatchView.baseOf(set, 0), 10 * LOT, "its base left over");
        // index 0 rested again at the same size: its base is what it was, so the settlement word is not rewritten
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, 3, 0, 0x1, [_o(T + 40 * S, 10 * LOT), 0, 0, 0]));
        (, uint256 set2) = book.batchOf(c, z, 3);
        assertEq(set2, set, "the settlement word unchanged");
        _mb(z, c, OloOps.maskW(OloOps.CANCEL, 3, 0x04, 0x4)); // some
        _mb(z, c, OloOps.ladderW(OloOps.REPLACE, true, 4, 0, T - 50 * S, 4 * LOT, 2, S)); // fills paid, all settled
        _mb(z, c, OloOps.ladderW(OloOps.REPLACE, false, 4, 0x02, T + 50 * S, 4 * LOT, 3, S)); // the side flipped
        _take(c, true, 2 * LOT, 0, _group(z, 4, 0x1, [T + 50 * S, 0, 0, 0]));
        _mb(z, c, OloOps.maskW(OloOps.CANCEL, 4, 0, 0xf)); // all
        assertEq(_slotWord(c, z, 4), 2, "cancelled out: USED kept");
        _mb(z, c, OloOps.ladderW(OloOps.POST, true, 4, 0x06, T - 57 * S, 4 * LOT, 2, S)); // a used slot, bids
        _mb(z, c, OloOps.ladderW(OloOps.REPLACE, false, 5, 0, T + 43 * S, 4 * LOT, 4, S)); // a never-written slot
        _place(z, c, false, T + 42 * S, 2 * LOT, 80, 0);
        _take(
            c, true, 5 * LOT, 0, bytes.concat(_ids(80, T + 42 * S), _group(z, 5, 0x3, [T + 43 * S, T + 44 * S, 0, 0]))
        );
        MarketWord before = c;
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 2_500)));
        _refresh();
        _mb(z, c, OloOps.ladderW(OloOps.REPLACE, false, 5, 0, T + 47 * S, 2 * LOT, 2, S));
        assertEq(BatchView.openOf(_slotWord(before, z, 5), 0), LOT, "slot 5 rests on in the version before");
        _mb(z, before, OloOps.maskW(OloOps.CLAIM, 5, 0, 0)); // index 0's fills, at that version's share
        _mb(z, before, OloOps.maskW(OloOps.CANCEL, 5, 0, 0xf));
        assertEq(_slotWord(before, z, 5), 2, "settled out there");
        assertEq(BatchView.openOf(_slotWord(c, z, 5), 1), 2 * LOT, "slot 5 of the current version");
    }

    /// `data` from `who` reverts with `err`; what the call logged before it reverted is dropped (no chain keeps it).
    /// setGlobalFeeFloor logs its floor before its step check, so a refused step leaves a GlobalFeeFloorSet in the
    /// recorder: every refusal of it goes through here or `_do`, never `vm.expectRevert`, else the next `_flush` would
    /// apply a floor that never moved.
    function _refusedBy(address who, bytes memory data, bytes4 err) internal {
        _refusedPay(who, 0, data, err);
    }

    /// `_refusedBy` sending `value` wei (a listing's fee).
    function _refusedPay(address who, uint256 value, bytes memory data, bytes4 err) internal {
        _flush();
        vm.deal(who, who.balance + value);
        vm.prank(who);
        (bool ok, bytes memory ret) = address(book).call{value: value}(data);
        vm.getRecordedLogs();
        assertFalse(ok, "refused");
        assertEq(bytes4(ret), err, "the refusal");
    }

    /// A modify that keeps its order (its tick and open amount) at a share of 0 by a maker whose quote account is
    /// empty (OLO_INDEXING 3's worked numbers at S = 1): the share set to 0 is the market's next version, three bids of
    /// 10,000,001 at T - 3S from the wallet rest there, each sold 4,000,000; without fills each modify keeping it is
    /// NoChange; with them the pool `modify`, a multicall MODIFY and a batch modify each pay the fills and move no
    /// escrow (a kept bid sub-order's rounding given back), the quote account left empty. The share set back to 6,000
    /// is another version: the kept orders rest on in theirs.
    function _kept(address z) internal {
        uint256 t = T - 3 * S;
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 0)));
        _refresh(); // the share-0 version: the orders below rest and settle there
        _must(z, abi.encodeCall(book.withdraw, (address(quote), _bal(z, quote))));
        _place(z, c, true, t, 10_000_001, 110, 0x02);
        _place(z, c, true, t, 10_000_001, 111, 0x02);
        _mb(z, c, OloOps.batchW(OloOps.POST, true, 8, 0x02, 0, [_o(t, 10_000_001), 0, 0, 0]));
        bytes4 noChange = IOloBookBase.NoChange.selector;
        bytes memory hdr = _hdr(c, c2);
        _refusedBy(z, _modifyData(c, OloOps.modifyW(110, t, 10_000_001, 0)), noChange);
        _refusedBy(
            z, abi.encodeCall(book.multicall, (0, bytes.concat(hdr, OloOps.modify(0, 111, t, 10_000_001)))), noChange
        );
        _refusedBy(z, _mbData(c, OloOps.batchW(OloOps.MODIFY, true, 8, 0, 0x1, [_o(t, 10_000_001), 0, 0, 0])), noChange);
        _take(c, false, 4_000_000, 0, _ids(110, t));
        _take(c, false, 4_000_000, 0, _ids(111, t));
        _take(c, false, 4_000_000, 0, _group(z, 8, 0x1, [t, 0, 0, 0]));
        uint256 pot = _pot(quote);
        _modify(z, c, 110, t, 6_000_001, 0);
        _must(z, abi.encodeCall(book.multicall, (0, bytes.concat(hdr, OloOps.modify(0, 111, t, 6_000_001)))));
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, true, 8, 0, 0x1, [_o(t, 6_000_001), 0, 0, 0]));
        assertEq(_bal(z, quote), 0, "a kept modify moves no escrow: the quote account stays empty");
        assertEq(_open(c, 110), 6_000_001, "resting on");
        if (S == 1) assertEq(_pot(quote) - pot, 3 * 199, "the fills' fee, 199 each, the pot's at share 0");
        _must(z, abi.encodeCall(book.deposit, (address(quote), 1e24)));
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 6_000)));
        _refresh(); // the kept orders rest on in the share-0 version
    }

    /// The listing defaults: a pair's share (named quote first) and a pair's share of 0, a listing at each; the global
    /// floor, a listing below it refused (FeeTooLow), a pair's floor under it (either token order) and a listing there
    /// at the global share; each floor setter's step (`_floorSteps`); a pair's floor of 0 and a listing at 0 ppm,
    /// lifted (0 refused again); then the pair share lifted and the global floor back to 0.
    function _levels() internal {
        address me = address(this);
        bytes4 tooLow = IOloBookBase.FeeTooLow.selector;
        uint8 f = _sigFigs();
        _must(me, abi.encodeCall(book.setPairMakerShare, (address(quote), address(weth), 3_000, true)));
        _must(me, abi.encodeCall(book.listMarketQuote, (address(weth), address(quote), 50, f, 0, 0)));
        _must(me, abi.encodeCall(book.setPairMakerShare, (address(weth), address(big), 0, true)));
        _must(me, abi.encodeCall(book.listMarketQuote, (address(weth), address(big), 100, f, 0, 0)));
        _must(me, abi.encodeCall(book.setGlobalFeeFloor, (100)));
        _refusedBy(me, abi.encodeCall(book.listMarketQuote, (address(weth), address(quote), 99, f, 1, 0)), tooLow);
        _must(me, abi.encodeCall(book.setPairFeeFloor, (address(quote), address(base), 30, true)));
        _refusedBy(me, abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 29, f, 1, 0)), tooLow);
        _must(me, abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 30, f, 1, 0)));
        _floorSteps();
        _must(me, abi.encodeCall(book.setPairFeeFloor, (address(big), address(base), 0, true)));
        _must(me, abi.encodeCall(book.listMarketQuote, (address(base), address(big), 0, f, 1e18, 0)));
        _must(me, abi.encodeCall(book.setPairFeeFloor, (address(base), address(big), 0, false)));
        _refusedBy(me, abi.encodeCall(book.listMarketQuote, (address(base), address(big), 0, f, 1, 0)), tooLow);
        _must(me, abi.encodeCall(book.setPairMakerShare, (address(weth), address(quote), 0, false)));
        _must(me, abi.encodeCall(book.setGlobalFeeFloor, (0)));
        uint32 n = book.marketCount();
        assertEq(book.configOf(n - 3).makerBps(), 3_000, "its pair's share, in its C at version 1");
        assertEq(book.configOf(n - 2).makerBps(), 0, "its pair's share, 0 set");
        assertEq(book.configOf(n - 1).makerBps(), 10_000, "the global share: its pair has none");
        (uint16 s0, bool listed, bool current) = book.makerShareOf(OloOps.key(book.configOf(n - 3)));
        assertTrue(s0 == 3_000 && listed && current, "makerShareOf(K): the current version's share");
    }

    /// Each floor setter moves the floor a listing meets by at most 10,000 ppm, up or down (FeeStepTooLarge, its last
    /// check: NotOwner and BadMarketConfig come first whatever the step), with the global floor at 100 and the
    /// fixture's pair at its own 30: the global floor 10,001 up refused, 10,000 up and back sent; a first pair floor
    /// 10,001 from the global one refused (WETH/BIG has none of its own); the pair's 30 moved 10,001 up refused,
    /// 10,000 up sent, then to 10,101, whose lift to the global 100 is refused until a step back to 10,100 makes it
    /// 10,000; then its 30 set again.
    function _floorSteps() internal {
        address me = address(this);
        bytes4 step = IOloBookBase.FeeStepTooLarge.selector;
        bytes4 bad = IOloBookBase.BadMarketConfig.selector;
        bytes4 notOwner = bytes4(keccak256("NotOwner()"));
        (address b, address q, address w, address g) = (address(base), address(quote), address(weth), address(big));
        _refusedBy(taker, abi.encodeCall(book.setGlobalFeeFloor, (10_101)), notOwner);
        _refusedBy(me, abi.encodeCall(book.setGlobalFeeFloor, (1_000_001)), bad);
        _refusedBy(me, abi.encodeCall(book.setGlobalFeeFloor, (10_101)), step);
        _must(me, abi.encodeCall(book.setGlobalFeeFloor, (10_100)));
        _must(me, abi.encodeCall(book.setGlobalFeeFloor, (100)));
        bytes memory first = abi.encodeCall(book.setPairFeeFloor, (w, g, 10_101, true));
        _refusedBy(taker, first, notOwner);
        _refusedBy(me, abi.encodeCall(book.setPairFeeFloor, (w, w, 10_101, true)), bad);
        _refusedBy(me, abi.encodeCall(book.setPairFeeFloor, (w, g, 1_000_001, true)), bad);
        _refusedBy(me, abi.encodeCall(book.setPairFeeFloor, (w, g, 10_101, false)), bad);
        _refusedBy(me, first, step);
        _refusedBy(me, abi.encodeCall(book.setPairFeeFloor, (b, q, 10_031, true)), step);
        _must(me, abi.encodeCall(book.setPairFeeFloor, (b, q, 10_030, true)));
        _must(me, abi.encodeCall(book.setPairFeeFloor, (q, b, 10_101, true)));
        _refusedBy(me, abi.encodeCall(book.setPairFeeFloor, (b, q, 0, false)), step);
        _must(me, abi.encodeCall(book.setPairFeeFloor, (b, q, 10_100, true)));
        _must(me, abi.encodeCall(book.setPairFeeFloor, (b, q, 0, false)));
        _must(me, abi.encodeCall(book.setPairFeeFloor, (q, b, 30, true)));
        (uint24 floor, uint24 global, bool set,,,) = book.pairDefaultsOf(b, q);
        assertTrue(set && floor == 30 && global == 100, "the pair's 30 under the global 100 again");
    }

    /// c2's versions and what an older version allows (OLO_INDEXING 1.1): orders and a slot rest in c2's current
    /// version, then its fee goes from 300 to 400 ppm, the next version (the same id and K, no listing, no listing fee
    /// paid although one is in force, 600 of its positions warmed). In the version before every rest is refused (a C
    /// where the book takes K: place, takeThenRest's rest, a post UnknownMarket; a modify, kept or not, a replace, a
    /// batch modify of a live slot, a stream's PLACE or MODIFY under its C MarketFrozen; a batch modify of an empty
    /// slot NoOrder; a CANCEL of its order under K NoOrder) and its orders fill at its own fee, cancel and claim (pool,
    /// batch, a stream under its C), a stream moves two bids to the current version ([its C, K]), a takeThenRest fills
    /// its ask and rests the rest in the current version, a position number and a slot number are live in both. Then a
    /// share version; NoChange for the share and the fee the market has, NotOwner and FeeStepTooLarge before a step of
    /// exactly 10,000; the fee set back to 400 and to 300, each a new version. The listing parameters stay those listed
    /// at: 300 is MarketExists, 400 a new market (paying the listing fee). TooManyVersions on a snapshot.
    function _versions(address a, address b) internal {
        address me = address(this);
        bytes4 notCurrent = IOloBookBase.MarketFrozen.selector;
        bytes4 unknown = IOloBookBase.UnknownMarket.selector;
        bytes4 noOrder = IOloBookBase.NoOrder.selector;
        _place(a, c2, false, T + 60 * S, 10 * LOT, 100, 0);
        _place(a, c2, true, T - 60 * S, 10 * LOT, 101, 0);
        _place(b, c2, false, T + 61 * S, 10 * LOT, 102, 0);
        _place(a, c2, true, T - 61 * S, 10 * LOT, 103, 0);
        _mb(b, c2, OloOps.ladderW(OloOps.POST, false, 7, 0, T + 62 * S, 5 * LOT, 3, S));
        _take(c2, true, 2 * LOT, 0, _ids(102, T + 61 * S));
        uint256 lf = 0.01 ether;
        _must(me, abi.encodeCall(book.setCurrentListingFee, (uint80(lf))));
        uint256 native = address(book).balance;
        uint32 n = book.marketCount();
        MarketWord old = c2;
        _must(me, abi.encodeCall(book.setMarketFee, (m2, 400, 600)));
        _refresh();
        assertEq(address(book).balance, native, "a fee change takes no value");
        assertEq(book.marketCount(), n, "and lists nothing");
        assertEq(c2.version(), old.version() + 1, "the market's next version");
        assertEq(MarketWord.unwrap(OloOps.key(c2)), MarketWord.unwrap(OloOps.key(old)), "its K unchanged");
        assertEq(book.orderWord(c2, 599), 1 << 94, "600 positions of the new version warmed");
        // refused: every rest in the version before
        _refusedBy(a, abi.encodeCall(book.place, (old, OloOps.placeW(false, T + 70 * S, LOT, 120, 0))), unknown);
        _refusedBy(a, _modifyData(old, OloOps.modifyW(100, T + 70 * S, LOT, 0)), notCurrent);
        _refusedBy(b, _modifyData(old, OloOps.modifyW(102, T + 61 * S, 8 * LOT, 0)), notCurrent); // kept: refused too
        _refusedBy(taker, abi.encodeCall(book.takeThenRest, (old, "", OloOps.restW(true, LOT, T, 0, 121))), unknown);
        _refusedBy(b, _mbRaw(old, OloOps.ladderW(OloOps.POST, false, 9, 0, T + 70 * S, LOT, 1, S)), unknown);
        _refusedBy(b, _mbData(old, OloOps.ladderW(OloOps.REPLACE, false, 7, 0, T + 70 * S, LOT, 1, S)), notCurrent);
        uint256[4] memory one = [_o(T + 70 * S, LOT), 0, 0, 0];
        _refusedBy(b, _mbData(old, OloOps.batchW(OloOps.MODIFY, false, 7, 0, 0x1, one)), notCurrent);
        _refusedBy(b, _mbData(old, OloOps.batchW(OloOps.MODIFY, false, 8, 0, 0x1, one)), noOrder); // no live slot
        bytes memory hdr = _hdr(old, OloOps.key(c2));
        bytes memory stream = bytes.concat(hdr, OloOps.place(0, T + 70 * S, false, LOT, 120));
        _refusedBy(a, abi.encodeCall(book.multicall, (0, stream)), notCurrent);
        stream = bytes.concat(hdr, OloOps.modify(0, 100, T + 70 * S, LOT));
        _refusedBy(a, abi.encodeCall(book.multicall, (0, stream)), notCurrent);
        stream = bytes.concat(hdr, OloOps.cancel(1, 103)); // K: the current version, where 103 holds no order
        _refusedBy(a, abi.encodeCall(book.multicall, (0, stream)), noOrder);
        // allowed: takes at its own fee (300 ppm), settles
        _take(old, true, LOT, 0, _ids(100, T + 60 * S));
        _take(old, false, LOT, 0, _ids(101, T - 60 * S));
        _take(old, true, 6 * LOT, 0, _group(b, 7, 0x3, [T + 62 * S, T + 63 * S, 0, 0]));
        _cancel(a, old, 100, 0);
        _claim(b, old, 102, 0);
        _mb(b, old, OloOps.maskW(OloOps.CLAIM, 7, 0, 0));
        _mb(b, old, OloOps.maskW(OloOps.CANCEL, 7, 0, 0x4));
        // the move (3.2): a's bids claimed or cancelled under the C before, placed again under K; 101 keeps its open
        // amount there, so position 101 holds a live order in each version
        stream = bytes.concat(
            hdr,
            OloOps.claim(0, 101),
            OloOps.cancel(0, 103),
            OloOps.place(1, T - 61 * S, true, 10 * LOT, 103),
            OloOps.place(1, T - 60 * S, true, 9 * LOT, 101)
        );
        _must(a, abi.encodeCall(book.multicall, (0, stream)));
        assertEq(_open(old, 101), 9 * LOT, "101 in the version before");
        assertEq(_open(c2, 101), 9 * LOT, "101 in the current version");
        // a takeThenRest filling b's ask there (8 LOT left) and resting the rest in the current version
        (uint256 rested, uint256 id) =
            _rested(old, OloOps.restW(true, 9 * LOT, T + 61 * S, 0, 130), _ids(102, T + 61 * S));
        assertEq(rested, LOT, "the rest");
        assertEq(id, _orderId(c2, 130), "in the current version: its tag above position 130");
        // slot 7 rests on in the version before (index 1 live): posted again in the current version, beside it
        _mb(b, c2, OloOps.ladderW(OloOps.REPLACE, false, 7, 0, T + 70 * S, 2 * LOT, 2, S));
        assertGt(BatchView.openOf(_slotWord(old, b, 7), 1), 0, "slot 7 live in both");
        // a share version, then the fee 10,000 up and back down to the listing's, each a version
        _must(me, abi.encodeCall(book.setMarketMakerShare, (m2, 1_234)));
        _refresh();
        bytes4 noChange = IOloBookBase.NoChange.selector;
        _refusedBy(me, abi.encodeCall(book.setMarketMakerShare, (m2, 1_234)), noChange);
        _refusedBy(me, abi.encodeCall(book.setMarketFee, (m2, 400, 0)), noChange);
        bytes memory far = abi.encodeCall(book.setMarketFee, (m2, 10_401, 0));
        _refusedBy(a, far, bytes4(keccak256("NotOwner()")));
        _refusedBy(me, far, IOloBookBase.FeeStepTooLarge.selector);
        _must(me, abi.encodeCall(book.setMarketFee, (m2, 10_400, 0)));
        _must(me, abi.encodeCall(book.setMarketFee, (m2, 400, 0))); // a fee set back: a new version
        _must(me, abi.encodeCall(book.setMarketFee, (m2, 300, 4))); // the listing's fee, a new version again
        _refresh();
        assertTrue(c2.feePpm() == 300 && c2.makerBps() == 1_234, "300 ppm at the share version's share");
        assertEq(c2.version(), old.version() + 5, "five versions after the one before the move");
        assertEq(book.marketCount(), n, "no listing on the way");
        // the parameters listed at stay taken; the fees moved to are free: a listing there is a new market
        uint8 f = _sigFigs();
        bytes memory at300 = abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 300, f, 1_000, 0));
        _refusedPay(a, lf, at300, IOloBookBase.MarketExists.selector);
        _mustPay(a, lf, abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 400, f, 1_000, 0)));
        assertEq(book.marketCount(), n + 1, "a new market at 400 ppm");
        _must(me, abi.encodeCall(book.setCurrentListingFee, (uint80(0))));
        _tooManyVersions();
    }

    /// TooManyVersions (1.1), on a snapshot: c2's registry word (slot 10 + id) written at version 65,534, a fee change
    /// makes 65,535; then the same fee is NoChange and a step past 10,000 ppm FeeStepTooLarge, both before it, and any
    /// other fee or share TooManyVersions. Nothing of it is replayed.
    function _tooManyVersions() internal {
        _flush();
        uint256 snap = vm.snapshotState();
        uint256 w = MarketWord.unwrap(c2);
        vm.store(address(book), bytes32(MARKETS_SLOT + m2), bytes32((w & ~(uint256(0xffff) << 208)) | (65_534 << 208)));
        uint24 fee = c2.feePpm();
        book.setMarketFee(m2, fee + 1, 0);
        assertEq(book.configOf(m2).version(), 65_535, "the last version");
        vm.expectRevert(IOloBookBase.NoChange.selector);
        book.setMarketFee(m2, fee + 1, 0);
        vm.expectRevert(IOloBookBase.FeeStepTooLarge.selector);
        book.setMarketFee(m2, fee + 1 + 10_001, 0);
        vm.expectRevert(IOloBookBase.TooManyVersions.selector);
        book.setMarketFee(m2, fee, 0);
        vm.expectRevert(IOloBookBase.NoChange.selector);
        book.setMarketMakerShare(m2, c2.makerBps());
        vm.expectRevert(IOloBookBase.TooManyVersions.selector);
        book.setMarketMakerShare(m2, 0);
        vm.getRecordedLogs(); // the snapshot's: never replayed
        vm.revertToState(snap);
        assertEq(MarketWord.unwrap(book.configOf(m2)), w, "the registry word as it was");
    }

    /// A book born with a global fee floor of 1,000 ppm (its own deployment: the fixture's is born with none), replayed
    /// from its first log: the constructor's FeeRecipientSet, then GlobalFeeFloorSet(1,000), set the indexer's floor
    /// with no step; a listing at 999 is refused (FeeTooLow) and one at 1,000 lists; the floor's first move steps from
    /// 1,000 (11,001 refused, 11,000 sent).
    function test_replay_a_book_born_with_a_floor() public {
        vm.recordLogs();
        book = _newBook(1_000);
        base = new MockERC20("USD Coin", "USDC", 6);
        quote = new MockERC20("Tether", "USDT", 6);
        _ixSeedOwner(address(this));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(book)) continue;
            bytes32 want = n == 0 ? IOloBookBase.FeeRecipientSet.selector : IOloBookBase.GlobalFeeFloorSet.selector;
            assertEq(logs[i].topics[0], want, "the constructor's two logs, in order");
            ++n;
        }
        assertEq(n, 2);
        _ixApplyLogs(address(book), logs);
        assertTrue(ixBorn);
        assertEq(ixGlobalFloor, 1_000, "the floor from the birth's GlobalFeeFloorSet");
        assertEq(ixPath[P_BIRTH], 1);
        address me = address(this);
        uint8 f = _sigFigs();
        bytes4 tooLow = IOloBookBase.FeeTooLow.selector;
        _refusedBy(me, abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 999, f, 1, 0)), tooLow);
        _must(me, abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 1_000, f, 1, 0)));
        bytes4 step = IOloBookBase.FeeStepTooLarge.selector;
        _refusedBy(me, abi.encodeCall(book.setGlobalFeeFloor, (11_001)), step);
        _must(me, abi.encodeCall(book.setGlobalFeeFloor, (11_000)));
        assertEq(ixGlobalFloor, 11_000);
        assertEq(ixPath[P_STEP_FULL], 1, "a step of exactly 10,000");
        _ixVerify();
    }

    /// Several versions in one transaction, as an owner contract batches them: c2's share then its fee (the fee's
    /// MarketConfigSet second, its PoolWarmed after it, warming the version that stays), then the fee walked on by
    /// 10,000 twice (a change past 10,000 ppm is several calls); a batch whose second step is 10,001 reverts whole. An
    /// order resting in version 1 through all of it fills at 300 ppm and settles at version 1's share. In one more
    /// transaction the fee recipient and the global floor set together log FeeRecipientSet, then GlobalFeeFloorSet: a
    /// setter's step, not the birth. The indexer follows each version and the book agrees.
    function test_replay_versions_in_one_transaction() public {
        _setUpRecorded();
        address a = _subMaker();
        _place(a, c2, false, T + 5 * S, 3 * LOT, 0, 0);
        MarketWord first = c2;
        OwnerBatch owner = new OwnerBatch();
        _must(address(this), abi.encodeCall(book.transferOwnership, (address(owner))));
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(book.acceptOwnership, ());
        _byOwner(owner, calls);
        calls = new bytes[](2);
        calls[0] = abi.encodeCall(book.setMarketMakerShare, (m2, 2_000));
        calls[1] = abi.encodeCall(book.setMarketFee, (m2, 10_300, 4));
        _byOwner(owner, calls);
        _refresh();
        assertEq(c2.version(), first.version() + 2, "two versions");
        assertTrue(c2.feePpm() == 10_300 && c2.makerBps() == 2_000, "the share's, then the fee's");
        assertEq(book.orderWord(c2, 3), 1 << 94, "the fee version's positions warmed");
        assertEq(ixPath[P_VERSIONS_TX], 1);
        calls[0] = abi.encodeCall(book.setMarketFee, (m2, 20_300, 0));
        calls[1] = abi.encodeCall(book.setMarketFee, (m2, 30_300, 0));
        _byOwner(owner, calls);
        calls[0] = abi.encodeCall(book.setMarketFee, (m2, 20_300, 0));
        calls[1] = abi.encodeCall(book.setMarketFee, (m2, 10_299, 0)); // 10,001 down
        _flush();
        (bool ok, bytes memory ret) = address(owner).call(abi.encodeCall(OwnerBatch.run, (address(book), calls)));
        vm.getRecordedLogs(); // the first step's logs, reverted with the batch
        assertFalse(ok);
        assertEq(bytes4(ret), IOloBookBase.FeeStepTooLarge.selector, "the whole batch reverted");
        _refresh();
        assertTrue(c2.feePpm() == 30_300 && c2.version() == first.version() + 4, "at 30,300, four versions on");
        assertEq(ixPath[P_VERSIONS_TX], 2);
        // version 1's order: filled at its own 300 ppm, settled at its share
        _take(first, true, LOT, 0, _ids(0, T + 5 * S));
        _claim(a, first, 0, 0);
        assertEq(ixPath[P_OLD_TAKE], 1);
        calls[0] = abi.encodeCall(book.setFeeRecipient, (FEE));
        calls[1] = abi.encodeCall(book.setGlobalFeeFloor, (10_000));
        _byOwner(owner, calls);
        assertEq(ixPath[P_BIRTH], 1, "the birth alone");
        assertEq(ixGlobalFloor, 10_000);
        assertEq(ixPath[P_STEP_FULL], 4, "three fee versions and the floor, 10,000 each");
        _ixVerify();
    }

    /// `owner`'s batch of `calls` to the book, one transaction: its logs applied and its flows checked.
    function _byOwner(OwnerBatch owner, bytes[] memory calls) internal {
        _flush();
        _snap();
        owner.run(address(book), calls);
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
    }

    /// Fees, the fee recipient, the global share, the listing fee (a paying listing, the native collection twice)
    /// and the ownership handover (a proposal withdrawn first), the new owner's first call a share version.
    function _admin() internal {
        _must(address(this), abi.encodeCall(book.collectFees, (address(quote))));
        _must(address(this), abi.encodeCall(book.collectFees, (address(base)))); // an empty pot: 0
        // a token no listing registered: UnknownToken, nothing logged (4.2)
        _flush();
        vm.expectRevert(IOloBookBase.UnknownToken.selector);
        book.collectFees(address(0xdead));
        assertEq(vm.getRecordedLogs().length, 0, "collectFees of an unknown token logs nothing");
        _must(address(this), abi.encodeCall(book.setFeeRecipient, (FEE)));
        _must(address(this), abi.encodeCall(book.setGlobalMakerShare, (4_000)));
        uint256 lf = 0.01 ether;
        _must(address(this), abi.encodeCall(book.setCurrentListingFee, (uint80(lf))));
        // the fee is exact: BadListingFee otherwise, nothing logged
        MockERC20 listed = new MockERC20("Listed", "LST", 6);
        bytes memory listing =
            abi.encodeCall(book.listMarketQuote, (address(listed), address(quote), 50, _sigFigs(), 1, 0));
        _flush();
        vm.deal(address(this), lf - 1);
        (bool ok,) = address(book).call{value: lf - 1}(listing);
        assertFalse(ok, "BadListingFee");
        assertEq(vm.getRecordedLogs().length, 0);
        uint256 held0 = address(book).balance; // `_versions`' paying listing
        _mustPay(address(this), lf, listing);
        assertEq(address(book).balance, held0 + lf);
        _must(address(this), abi.encodeCall(book.collectFees, (address(0)))); // the listing fees, to FEE
        _must(address(this), abi.encodeCall(book.collectFees, (address(0)))); // nothing left: 0
        _must(address(this), abi.encodeCall(book.setCurrentListingFee, (uint80(0))));
        address a = _subMaker();
        _place(a, c2, false, T, 100 * LOT, 90, 0);
        _take(c2, true, 100 * LOT, 0, _ids(90, T));
        _claim(a, c2, 90, 0);
        _must(address(this), abi.encodeCall(book.collectFees, (address(quote)))); // to the new recipient
        _must(address(this), abi.encodeCall(book.collectFees, (address(big))));
        _must(address(this), abi.encodeCall(book.transferOwnership, (address(0xBAD))));
        _must(address(this), abi.encodeCall(book.transferOwnership, (address(0)))); // withdrawn
        _must(address(this), abi.encodeCall(book.transferOwnership, (NEXT_OWNER)));
        _must(NEXT_OWNER, abi.encodeCall(book.acceptOwnership, ()));
        _must(NEXT_OWNER, abi.encodeCall(book.setMarketMakerShare, (mw, 10_000)));
        _refresh();
    }

    /// OLO_INDEXING 7's cases, each call in a block of its own so that its BatchUpdated is the block's first book log:
    /// ordinal(E, i) = block x 2^40 + i. A sub-order keeps its place unless the maker moves its tick, raises its open
    /// amount or flips the side; a cancel or a claim that empties it removes it; a take never moves it; a replace that
    /// keeps a sub-order's place still starts a new incarnation.
    function test_replay_batch_queue() public {
        _setUpRecorded();
        address z = _subMaker();
        uint16 sl = 9;
        uint256[4] memory t = [T + S, T + 2 * S, T + 3 * S, T + 4 * S];
        uint256 bn = vm.getBlockNumber(); // via-IR may hold block.number across vm.roll
        vm.roll(++bn);
        _mb(z, c, OloOps.ladderW(OloOps.POST, false, sl, 0, t[0], 4 * LOT, 4, S));
        uint256 e = bn << 40;
        _queueIs(z, sl, [e, e | 1, e | 2, e | 3], "a post of 4: ordinal(E, i)");
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, sl, 0, 0x1, [_o(t[0], 3 * LOT), 0, 0, 0]));
        _queueIs(z, sl, [e, e | 1, e | 2, e | 3], "the amount lowered at the tick: kept");
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, sl, 0, 0x2, [uint256(0), _o(t[1], 6 * LOT), 0, 0]));
        uint256 e1 = bn << 40;
        _queueIs(z, sl, [e, e1 | 1, e | 2, e | 3], "the amount raised: new");
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, sl, 0, 0x4, [uint256(0), 0, _o(T + 5 * S, 4 * LOT), 0]));
        uint256 e2 = bn << 40;
        _queueIs(z, sl, [e, e1 | 1, e2 | 2, e | 3], "the tick moved: new");
        vm.roll(++bn);
        _take(c, true, 4 * LOT, 0, _group(z, sl, 0x8, [uint256(0), 0, 0, t[3]]));
        _queueIs(z, sl, [e, e1 | 1, e2 | 2, e | 3], "a take: kept");
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, sl, 0, 0x8, [uint256(0), 0, 0, _o(t[3], 4 * LOT)]));
        uint256 e3 = bn << 40;
        _queueIs(z, sl, [e, e1 | 1, e2 | 2, e3 | 3], "a fully filled one rested again: new");
        vm.roll(++bn);
        _mb(z, c, OloOps.maskW(OloOps.CANCEL, sl, 0, 0x1));
        _queueIs(z, sl, [0, e1 | 1, e2 | 2, e3 | 3], "cancel of one: removed, the others kept");
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.MODIFY, false, sl, 0, 0x1, [_o(t[0], 2 * LOT), 0, 0, 0]));
        uint256 e4 = bn << 40;
        _queueIs(z, sl, [e4, e1 | 1, e2 | 2, e3 | 3], "an empty index: new, the others kept");
        bytes32 k = _ixSlotKeyOf(m, c.version(), z, sl);
        uint32[4] memory inc = ixSlot[k].incarnation;
        uint256 w = _slotWord(c, z, sl);
        uint256[4] memory same;
        for (uint256 i; i < 4; ++i) {
            same[i] = _o(BatchView.tickOf(w, i), BatchView.openOf(w, i));
        }
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.REPLACE, false, sl, 0, 0, same));
        _queueIs(z, sl, [e4, e1 | 1, e2 | 2, e3 | 3], "a replace with the same orders: all kept");
        for (uint256 i; i < 4; ++i) {
            assertEq(ixSlot[k].incarnation[i], inc[i] + 1, "5.3: a replace starts new incarnations");
        }
        same[2] = _o(T + 6 * S, 4 * LOT);
        vm.roll(++bn);
        _mb(z, c, OloOps.batchW(OloOps.REPLACE, false, sl, 0, 0, same));
        uint256 e5 = bn << 40;
        _queueIs(z, sl, [e4, e1 | 1, e5 | 2, e3 | 3], "a replace with one changed: only it new");
        vm.roll(++bn);
        _mb(z, c, OloOps.ladderW(OloOps.REPLACE, true, sl, 0, T - S, 4 * LOT, 2, S));
        uint256 e6 = bn << 40;
        _queueIs(z, sl, [e6, e6 | 1, 0, 0], "a replace flipping the side: all new");
        vm.roll(++bn);
        _take(c, false, 6 * LOT, 0, _group(z, sl, 0x3, [T - S, T - 2 * S, 0, 0])); // 4 and 2
        vm.roll(++bn);
        _mb(z, c, OloOps.maskW(OloOps.CLAIM, sl, 0, 0));
        _queueIs(z, sl, [0, e6 | 1, 0, 0], "a claim: the fully filled one removed, the part filled one kept");
        // a pool order: its place kept by a modify that lowers it at its tick, reset by one that moves it
        vm.roll(++bn);
        _place(z, c, false, T + 9 * S, 5 * LOT, 30, 0);
        uint256 e7 = bn << 40;
        assertEq(_ixPoolQueueOf(m, c.version(), 30), e7, "7: a placed order's ordinal");
        vm.roll(++bn);
        _modify(z, c, 30, T + 9 * S, 4 * LOT, 0);
        assertEq(_ixPoolQueueOf(m, c.version(), 30), e7, "7: a pool order lowered at its tick: kept");
        vm.roll(++bn);
        _modify(z, c, 30, T + 10 * S, 4 * LOT, 0);
        assertEq(_ixPoolQueueOf(m, c.version(), 30), bn << 40, "7: moved: new");
        _ixVerify();
    }

    /// `test_replay_fills_long`'s posts into `z`'s slots `from` .. `to - 1`: four asks of one wei at T + S each.
    function longPosts(address z, uint16 from, uint16 to) external {
        for (uint16 sl = from; sl < to; ++sl) {
            _mb(z, c, OloOps.ladderW(OloOps.POST, false, sl, 0, T + S, 1, 4, 0));
        }
    }

    function _queueIs(address z, uint16 sl, uint256[4] memory want, string memory what) internal view {
        for (uint256 i; i < 4; ++i) {
            assertEq(_ixQueueOf(m, c.version(), z, sl, i), want[i], string.concat("7: ", what));
        }
    }

    /// OLO_INDEXING 4.4: a kind 1 segment's records (23 + 6n a slot that filled) outgrow its groups (23 + 4 x named):
    /// 570 slots of four, each named by four groups of one, 61,560 bytes of groups; a buy of all 2,280 logs 66,120
    /// bytes of records under its 3-byte length. The indexer replays it exactly.
    function test_replay_fills_long() public {
        _setUpRecorded();
        address z = _subMaker();
        for (uint16 sl; sl < 570; sl += 30) {
            this.longPosts(z, sl, sl + 30); // a call frame each: memory grows with every call replayed
        }
        bytes memory groups = new bytes(61_560);
        uint256 len;
        for (uint16 sl; sl < 570; ++sl) {
            for (uint8 i; i < 4; ++i) {
                bytes memory g = OloOps.slotGroupAt(z, sl, uint8(1 << i), T + S);
                for (uint256 b; b < 27; ++b) {
                    groups[len++] = g[b];
                }
            }
        }
        assertEq(len, 61_560, "the groups fit their segment");
        _flush();
        _snap();
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.batchList(groups), OloOps.tagW(c, OloOps.takeW(true, 2_280, 0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes memory fills;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == TAKE) {
                (,,,, fills) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bytes));
            }
        }
        assertEq(fills.length, 4 + 66_120, "2,280 records of one fill");
        assertEq(uint8(fills[0]), 1, "kind 1");
        assertEq(_u24(fills, 1), 66_120, "its length, 3 bytes");
        uint256 r0 = ixRecords;
        checking = true;
        _ixApplyLogs(address(book), logs);
        checking = false;
        assertEq(ixPath[P_FILLS_LONG], 1, "a segment past 65,535 bytes");
        assertEq(ixRecords, r0 + 2_280, "every record");
        _ixVerify();
    }

    /// A Take whose fills do not parse (4.4): its segment's length run past the fills, or a record count other than
    /// `count`. The indexer refuses it (the market would be flagged for a resync).
    function test_replay_unparseable_fills_refused() public {
        _setUpRecorded();
        _place(_subMaker(), c, false, T + S, 5 * LOT, 0, 0);
        _flush();
        vm.prank(taker);
        book.take(OloOps.key(c), _ids(0, T + S), OloOps.tagW(c, OloOps.takeW(true, 1, 0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "the Take alone");
        (uint256 pk, uint256 baseAmount, uint256 q, uint256 fee, bytes memory fills) =
            abi.decode(logs[0].data, (uint256, uint256, uint256, uint256, bytes));
        assertEq(fills.length, 4 + 9, "one pool record");
        assertEq(_u24(fills, 1), 9, "its length, 3 bytes");
        bytes memory cut = new bytes(fills.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = fills[i];
        }
        logs[0].data = abi.encode(pk, baseAmount, q, fee, cut);
        vm.expectRevert(bytes("Take: the fills parse to their end with count records (4.4)"));
        this.applyLogs(logs);
        logs[0].data = abi.encode(pk + (1 << 8), baseAmount, q, fee, fills);
        vm.expectRevert(bytes("Take: the fills parse to their end with count records (4.4)"));
        this.applyLogs(logs);
    }

    /// OLO_INDEXING 3, takeThenRest's refusals in their order, by an account that holds nothing. The walk reads no
    /// listing: under a K no market has (the fixture's K under id 99) an empty list fills nothing and the rest is
    /// placed: BadFlags (FOK, QUOTE) and ZeroSize first, TickOutOfRange (a limit below the makers' floor, a remainder
    /// that would rest at one past the grid), then UnknownMarket (the rest's market check: the word is no listed
    /// market's K) before the settlement; the fixture's C, a tag where K belongs, is UnknownMarket the same way. A
    /// remainder worth less than minQuote rests nothing and moves nothing, but its limit is still checked. An older
    /// version's C that fills everything passes (nothing rests: restOrderId 0). Under the fixture's K a busy position
    /// is SlotBusy, a free one the settlement's InsufficientBalance.
    function test_take_then_rest_refusal_order() public {
        _setUpRecorded();
        address none = address(0xA0B0);
        uint256 id99 = uint256(99) << 224;
        MarketWord kx = MarketWord.wrap(MarketWord.unwrap(OloOps.key(c)) & ~(uint256(type(uint32).max) << 224) | id99);
        uint32 p = 4_000_000_000;
        _restRefused(none, kx, OloOps.restW(true, 1, T + S, 0x80, p), IOloBookBase.BadFlags.selector);
        _restRefused(none, kx, OloOps.restW(true, 1, T + S, 0x02, p), IOloBookBase.BadFlags.selector);
        _restRefused(none, kx, OloOps.restW(true, 0, T + S, 0, p), IOloBookBase.ZeroSize.selector);
        _restRefused(none, kx, OloOps.restW(true, 1, 300_000, 0, p), IOloBookBase.TickOutOfRange.selector);
        _restRefused(none, kx, OloOps.restW(true, 1, 66_600_000, 0, p), IOloBookBase.TickOutOfRange.selector);
        _restRefused(none, kx, OloOps.restW(true, 1, T + S, 0, p), IOloBookBase.UnknownMarket.selector);
        _restRefused(none, c, OloOps.restW(true, 1, T + S, 0, p), IOloBookBase.UnknownMarket.selector);
        // c2: minQuote 1,000, so a remainder of 999 wei at P ~ 1 does not rest, and nothing moves
        MarketWord k2 = OloOps.key(c2);
        vm.prank(none);
        (uint256 b0, uint256 q0, uint256 rested, uint256 id) =
            book.takeThenRest(k2, "", OloOps.tagW(c2, OloOps.restW(true, 999, T, 0, p)));
        assertEq(b0 + q0 + rested + id, 0, "a remainder below minQuote: nothing rests, nothing moves");
        _restRefused(none, k2, OloOps.restW(true, 999, 300_000, 0, p), IOloBookBase.TickOutOfRange.selector);
        // an ask in the fixture's version 1, then a share version: version 1's C as the word fills it whole
        address mk = _subMaker();
        vm.prank(mk);
        book.place(OloOps.key(c), OloOps.placeW(false, T + S, LOT, 7, 0));
        MarketWord first = c;
        _setMarketShare(5_000);
        vm.prank(taker);
        (b0,, rested, id) = book.takeThenRest(first, _ids(7, T + S), OloOps.restW(true, LOT, T + S, 0, p));
        assertTrue(b0 == LOT && rested == 0 && id == 0, "version 1's C, filled whole: nothing rests");
        vm.prank(mk);
        book.place(OloOps.key(c), OloOps.placeW(true, T - S, LOT, p, 0));
        MarketWord k = OloOps.key(c);
        _restRefused(none, k, OloOps.restW(true, 1, T + S, 0, p), IOloBookBase.SlotBusy.selector);
        _restRefused(none, k, OloOps.restW(true, 1, T + S, 0, p + 1), IOloBookBase.InsufficientBalance.selector);
    }

    /// takeThenRest(k, "", params) by `who` reverts with `err`.
    function _restRefused(address who, MarketWord k, uint256 params, bytes4 err) internal {
        vm.prank(who);
        vm.expectRevert(err);
        book.takeThenRest(k, "", params);
    }

    /// `_ixApplyLogs` in its own call frame (for `vm.expectRevert`).
    function applyLogs(Vm.Log[] memory logs) external {
        _ixApplyLogs(address(book), logs);
    }

    /// OLO_INDEXING 6's worked table on the fixture's pair at 6 significant figures (6/6 decimals, 50 ppm, minQuote 1:
    /// the fixture market itself at 6, a listing beside it at 5, 4 and 3, whose spacings the ticks are off), to the
    /// wei: an ask of 5e12 (q 4) at 34,334,567 (P 2.34567) and a bid of 5e12 at 34,334,467; requests of 1,111,000.
    /// Base-mode sell and buy, their executable forms E and B', the quote-mode buy and its paid fixed point, the
    /// quote-mode sell and its A', then a q 0 ask of 5,000 one tick up as an absorber.
    function test_replay_executable_amounts() public {
        _setUpRecorded();
        MarketWord c6 = c;
        if (_sigFigs() != 6) {
            _must(address(this), abi.encodeCall(book.listMarketQuote, (address(base), address(quote), 50, 6, 1, 0)));
            c6 = book.configOf(book.marketCount());
        }
        uint256 tk = 34_334_567;
        uint256 tb = 34_334_467;
        _place(_subMaker(), c6, false, tk, 5e12, 0, 0);
        _place(_subMaker(), c6, true, tb, 5e12, 1, 0);
        bytes memory ask = _ids(0, tk);
        bytes memory bid = _ids(1, tb);
        (uint256 b, uint256 q) = _taken(c6, OloOps.takeW(false, 1_111_000, 0), bid);
        assertEq(b, 1_110_000, "sell 1,111,000: 1,110,000 fill");
        assertEq(q, 2_602_452, "for 2,602,452");
        (b, q) = _taken(c6, OloOps.fokW(false, 1_110_000, 0, 0), bid);
        assertEq(q, 2_602_452, "E fills the same, strict FOK");
        (b, q) = _taken(c6, OloOps.takeW(true, 1_111_000, 0), ask);
        assertEq(b, 1_110_000, "buy 1,111,000: 1,110,000 fill");
        assertEq(q, 2_603_825);
        (b, q) = _taken(c6, OloOps.fokW(true, 1_120_000, 0, 9_000), ask);
        assertEq(b, 1_120_000, "B' = 1,120,000");
        assertEq(q, 2_627_283);
        (b, q) = _taken(c6, OloOps.quoteW(true, 1_111_000, 0), ask);
        assertEq(b, 470_000, "a quote-mode buy of 1,111,000: 47 units");
        assertEq(q, 1_102_521, "8,479 not pulled");
        (b, q) = _taken(c6, OloOps.fokW(true, 1_102_521, OloOps.QUOTE, 0), ask);
        assertEq(q, 1_102_521, "the paid amount is a fixed point");
        (b, q) = _taken(c6, OloOps.quoteW(false, 1_111_000, 0), bid);
        assertEq(b, 470_000, "a quote-mode sell for 1,111,000: 47 units");
        assertEq(q, 1_101_938);
        (b, q) = _taken(c6, OloOps.fokW(false, 1_125_386, OloOps.QUOTE, 14_386), bid);
        assertEq(b, 480_000, "A' = 1,125,386 sells 48 units");
        assertEq(q, 1_125_384);
        (b, q) = _taken(c6, OloOps.quoteW(false, 1_125_385, 0), bid);
        assertEq(b, 470_000, "1,125,385 sells 47");
        _place(_subMaker(), c6, false, tk + 1, 5_000, 2, 0);
        (b, q) = _taken(c6, OloOps.takeW(true, 1_111_000, 0), bytes.concat(ask, _ids(2, tk + 1)));
        assertEq(b, 1_111_000, "the absorber fills the residual");
        assertEq(q, 2_606_171);
        _ixVerify();
    }

    /// The reference indexer's money and units (written from OLO_INDEXING 1.2's formulas) are the book's (PriceGrid,
    /// OloMath) over the grid and the amounts a call carries.
    function testFuzz_indexer_money_is_the_grids(uint256 amount, uint256 tick, uint256 ppm) public pure {
        amount = bound(amount, 0, (1 << 112) - 1);
        tick = bound(tick, 1, PriceGrid.MAX_TICK);
        ppm = bound(ppm, 0, 1_000_000);
        (uint256 q, uint256 units) = OloMath.toUnits(amount);
        (uint256 q2, uint256 units2) = _toUnits(amount);
        assertEq(q2, q, "toUnits: q");
        assertEq(units2, units, "toUnits: units");
        uint256 stored = units * 10 ** q;
        assertEq(_quoteDown(stored, tick), PriceGrid.quoteDown(stored, tick), "quoteDown");
        assertEq(_quoteUp(stored, tick), PriceGrid.quoteUp(stored, tick), "quoteUp");
        assertEq(_feeDown(stored, tick, ppm), PriceGrid.feeDown(stored, tick, ppm), "feeDown");
    }

    // ------------------------------------------------------------------ the fuzz

    struct Run {
        uint256 seed;
        address[3] mk;
        address owner;
    }

    /// Random operations by three makers and the taker over the four markets (positions 0-11, batch slots 0-1 of each
    /// maker on the fixture and the WETH market), base- and quote-mode takes with FOK, every call's flows checked,
    /// then the logs' state compared with the chain. The owner's fee and share changes make versions; from then on a
    /// step acts a third of the time in one of the market's older versions (a take's or a takeThenRest's fills, a
    /// cancel, a claim, a batch cancel or claim, a stream's CANCEL and CLAIM under its C; a place, a post and a rest
    /// land in the current version whichever version the step names, and a modify or a replace there is refused), and
    /// a multicall header names a current version by its K half the time.
    /// forge-config: default.fuzz.runs = 200
    function testFuzz_replay_full(uint256 seed) public {
        _fuzzRun(seed, 100);
    }

    /// Over four seeds of 60 steps the fuzz reaches fee and share versions, takes and settles in older versions (pool,
    /// batch, a stream's ops under an older C), takeThenRests filling an older version, and multicall ops under a
    /// header K; the indexer follows them all.
    function test_replay_fuzz_reaches_older_versions_and_key_headers() public {
        uint256[6] memory n;
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            uint256[6] memory got = this.reach(uint256(keccak256(abi.encode("replay reach", i))));
            vm.revertToState(snap);
            for (uint256 j; j < 6; ++j) {
                n[j] += got[j];
            }
        }
        emit log_named_uint("versions made", n[0]);
        emit log_named_uint("takes in an older version", n[1]);
        emit log_named_uint("settles in an older version", n[2]);
        emit log_named_uint("stream ops under an older C", n[3]);
        emit log_named_uint("streams with an op under a K", n[4]);
        emit log_named_uint("takeThenRests filling an older version", n[5]);
        for (uint256 i; i < 6; ++i) {
            assertGt(n[i], 0, "the fuzz reaches it");
        }
    }

    /// One fuzz run of 60 steps in a call frame of its own (memory grows with every call replayed), and what it reached.
    function reach(uint256 seed) external returns (uint256[6] memory n) {
        _fuzzRun(seed, 60);
        n[0] = ixPath[P_FEE_VERSION] + ixPath[P_SHARE_VERSION];
        n[1] = ixPath[P_OLD_TAKE];
        n[2] = ixPath[P_OLD_SETTLE] + ixPath[P_OLD_BATCH];
        n[3] = ixPath[P_OLD_OP];
        n[4] = ixPath[P_KEY_HEADER];
        n[5] = ixPath[P_REST_ACROSS];
    }

    function _fuzzRun(uint256 seed, uint256 steps) internal {
        _setUpRecorded();
        Run memory r;
        r.seed = seed;
        r.mk = [_subMaker(), _subMaker(), _subMaker()];
        r.owner = address(this);
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 6_000)));
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (mw, 7_500)));
        _refresh();
        for (uint256 step; step < steps; ++step) {
            r.seed = uint256(keccak256(abi.encode(r.seed, step)));
            _step(r);
        }
        _ixVerify();
        _solvent();
    }

    /// One of `mc`'s market's older versions, picked by `r`; `mc` when the market has none.
    function _older(MarketWord mc, uint256 r) internal view returns (MarketWord) {
        uint256 n;
        for (uint256 i; i < olderC.length; ++i) {
            if (_is(olderC[i], mc)) ++n;
        }
        if (n == 0) return mc;
        r %= n;
        for (uint256 i; i < olderC.length; ++i) {
            if (!_is(olderC[i], mc)) continue;
            if (r == 0) return olderC[i];
            --r;
        }
        return mc;
    }

    /// A multicall header word for version `x`: its market's K when it is the current version and `r` is even, else
    /// its C.
    function _hw(MarketWord x, uint256 r) internal view returns (MarketWord) {
        bool current = MarketWord.unwrap(book.configOf(x.marketId())) == MarketWord.unwrap(x);
        return current && r & 1 == 0 ? OloOps.key(x) : x;
    }

    /// One maker's four slots on the fixture or the WETH market, pounded: takes naming random sub-orders of one or
    /// two slots (partial fills, stale entries skipped alone, a slot on the taker's side skipped whole), base or quote
    /// mode, modifies of random indices (moved, resized, filled again from empty, at a left-over base), claims,
    /// cancels of random masks and replaces (the side flipped now and then); every call's flows checked, then the
    /// slots and the pots compared with the chain.
    /// forge-config: default.fuzz.runs = 200
    function testFuzz_replay_batch_slots(uint256 seed) public {
        _setUpRecorded();
        address z = _subMaker();
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (m, 6_000)));
        _must(address(this), abi.encodeCall(book.setMarketMakerShare, (mw, 7_500)));
        _refresh();
        MarketWord cc = seed & 1 == 0 ? c : cw;
        for (uint16 sl; sl < 4; ++sl) {
            _mb(z, cc, _fuzzLadder(cc, OloOps.POST, sl, 0, uint256(keccak256(abi.encode(seed, sl)))));
        }
        for (uint256 step; step < 60; ++step) {
            _slotStep(z, cc, uint256(keccak256(abi.encode(seed, step, "step"))));
        }
        _ixVerify();
        _solvent();
        assertGe(weth.balanceOf(address(book)), _pot(weth), "weth solvent");
    }

    /// One step of `testFuzz_replay_batch_slots` on `z`'s slot `s % 4`; a slot left with nothing live is posted
    /// again.
    function _slotStep(address z, MarketWord cc, uint256 s) internal {
        uint16 sl = uint16(s % 4);
        uint256 a = (s >> 8) % 10;
        uint8 flags = uint8((s >> 12) % 4) * 2;
        if (a < 6) {
            uint256 w = _slotWord(cc, z, sl);
            bool buy = w & 1 == 0;
            if ((s >> 16) % 8 == 0) buy = !buy; // the taker's own side: the slot skipped whole
            bytes memory groups = _slotGroup(z, sl, w, buy, s >> 20, cc);
            if ((s >> 40) & 1 == 1) {
                uint16 other = uint16((s >> 41) % 4);
                groups = bytes.concat(groups, _slotGroup(z, other, _slotWord(cc, z, other), buy, s >> 44, cc));
            }
            if (groups.length != 0) {
                bytes memory list = OloOps.batchList(groups);
                _do(taker, _takeData(cc, _fuzzTakeW(cc, buy, s >> 64), list));
            }
        } else if (a == 6) {
            _do(z, _mbData(cc, _fuzzModify(cc, sl, flags, _slotWord(cc, z, sl), s >> 20)));
        } else if (a == 7) {
            _do(z, _mbData(cc, OloOps.maskW(OloOps.CLAIM, sl, flags, 0)));
        } else if (a == 8) {
            _do(z, _mbData(cc, OloOps.maskW(OloOps.CANCEL, sl, flags, uint8(1 + (s >> 20) % 15))));
        } else {
            _do(z, _mbData(cc, _fuzzLadder(cc, OloOps.REPLACE, sl, flags, s >> 20)));
        }
        if (_liveOf(_slotWord(cc, z, sl)) == 0) {
            _mb(z, cc, _fuzzLadder(cc, OloOps.POST, sl, 0, s >> 128));
        }
    }

    /// A take's params on market `cc` from `s`: base mode (often small, so orders fill in part) or quote mode, now and
    /// then fill-or-kill with a tolerance of the whole amount (it passes) or none (it may revert, and is then skipped),
    /// now and then in wallet mode.
    function _fuzzTakeW(MarketWord cc, bool buy, uint256 s) internal view returns (uint256) {
        uint8 mode = uint8(s % 2);
        bool inQuote = (s >> 1) % 3 == 0;
        uint256 amount =
            inQuote ? _budget(cc, s >> 8) : (s >> 2) % 3 == 0 ? _amt(cc, s >> 8) : 1 + (s >> 8) % _amt(cc, s >> 40);
        if (inQuote) mode |= OloOps.QUOTE;
        uint256 fok = (s >> 4) % 5;
        if (fok == 0) return OloOps.fokW(buy, amount, mode, 0);
        if (fok == 1) return OloOps.fokW(buy, amount, mode, amount < 1 << 77 ? amount : (1 << 77) - 1);
        return OloOps.takeW(buy, amount, mode);
    }

    /// A group naming the sub-orders of `z`'s slot (main word `w`) a take on side `buy` would fill, each at its tick;
    /// now and then one left out, every index named (empty ones too), or an entry one spacing better for the taker
    /// than the sub-order (stale: skipped alone). Empty when it names none.
    function _slotGroup(address z, uint16 sl, uint256 w, bool buy, uint256 s, MarketWord cc)
        internal
        view
        returns (bytes memory)
    {
        uint8 mask;
        uint256[4] memory ticks;
        bool all = s % 7 == 0;
        for (uint256 i; i < 4; ++i) {
            (uint256 tick,, uint256 open) = BatchView.subOf(w, i);
            if (!all && (open == 0 || (s >> (4 + i)) % 5 == 0)) continue;
            mask |= uint8(1 << i);
            ticks[i] = tick == 0 ? _mid(cc) : tick;
            if ((s >> (8 + 2 * i)) % 6 == 0) ticks[i] = buy ? ticks[i] - S : ticks[i] + S;
        }
        return mask == 0 ? bytes("") : OloOps.slotGroup(z, sl, mask, ticks);
    }

    /// The sub-orders of a main word that are not empty.
    function _liveOf(uint256 w) internal pure returns (uint256 mask) {
        for (uint256 i; i < 4; ++i) {
            if (BatchView.tickOf(w, i) != 0) mask |= 1 << i;
        }
    }

    /// A modify of the indices `s` picks: a live sub-order moved (a spacing or two) or resized, an empty index given a
    /// new sub-order on the slot's side (now and then at the amount it held before, its base left over).
    function _fuzzModify(MarketWord cc, uint16 sl, uint8 flags, uint256 w, uint256 s)
        internal
        view
        returns (uint256[3] memory)
    {
        uint8 mask = uint8(1 + s % 15);
        bool bid = w & 1 == 1;
        uint256[4] memory o;
        for (uint256 i; i < 4; ++i) {
            if ((mask >> i) & 1 == 0) continue;
            uint256 r = uint256(keccak256(abi.encode(s, i)));
            uint256 tick = BatchView.tickOf(w, i);
            if (tick == 0) tick = bid ? _mid(cc) - S : _mid(cc) + S;
            if (r % 3 == 0) tick = bid ? tick - S * (1 + (r >> 2) % 2) : tick + S * (1 + (r >> 2) % 2);
            o[i] = OloOps.sub(tick, _amt(cc, r >> 8));
        }
        uint256[3] memory p = OloOps.batchW(OloOps.MODIFY, bid, sl, flags, mask, o);
        return p;
    }

    /// A post or a replace of 1 to 4 sub-orders of one side (`s` picks it) near the market's middle, one spacing apart
    /// away from it.
    function _fuzzLadder(MarketWord cc, uint8 kind, uint16 sl, uint8 flags, uint256 s)
        internal
        view
        returns (uint256[3] memory)
    {
        bool bid = s & 1 == 1;
        uint256 off = S * (1 + (s >> 1) % 4);
        uint256 from = bid ? _mid(cc) - off : _mid(cc) + off;
        return OloOps.ladderW(kind, bid, sl, flags, from, _amt(cc, s >> 8), 1 + (s >> 40) % 4, S);
    }

    /// A market by `s`: the fixture's 4 in 10, the pair at 300 ppm 2, WETH 3, the decade-56 market 1.
    function _market(uint256 s) internal view returns (MarketWord) {
        uint256 i = s % 10;
        return i < 4 ? c : i < 6 ? c2 : i < 9 ? cw : cb;
    }

    function _mid(MarketWord cc) internal view returns (uint256) {
        return _is(cc, cw) ? TW : _is(cc, cb) ? TB : T;
    }

    /// An order's or a take's amount on market `cc`: on the fixture's pair a few whole tokens give or take a few wei (q
    /// 0) or one of the larger amounts: 1e10 (1e9 units of 10), 1,234,567,891 (q 1, stores ...890), 1,073,741,829 (q
    /// 1, stores 1,073,741,820, which alone reads as q 0) or 12,345,678,901 (q 2, stores ...900); on the WETH market
    /// from 5e8 (q 0) to 2e19 (q 10); on the decade-56 market a few hundred base wei to a few tokens.
    function _amt(MarketWord cc, uint256 r) internal view returns (uint256) {
        if (_is(cc, cw)) {
            uint256 size = r % 3;
            if (size == 0) return 5e8 + (r >> 8) % 1e9;
            if (size == 1) return 1e15 + (r >> 8) % 1e18;
            return 1e18 + (r >> 8) % 2e19;
        }
        if (_is(cc, cb)) return 100 + (r >> 8) % 3e6;
        uint256 k = r % 10;
        if (k == 6) return 1e10;
        if (k == 7) return 1_234_567_891;
        if (k == 8) return 1_073_741_829;
        if (k == 9) return 12_345_678_901;
        return (1 + k) * LOT + (r >> 8) % 7;
    }

    /// A quote-mode budget on market `cc`, quote wei: about what `_amt` is worth there.
    function _budget(MarketWord cc, uint256 r) internal view returns (uint256) {
        if (_is(cc, cw)) return 1 + r % 5e10;
        if (_is(cc, cb)) return 1e18 + r % 3e24;
        return 1 + r % 2e10;
    }

    function _step(Run memory r) internal {
        uint256 s = r.seed;
        address who = r.mk[s % 3];
        MarketWord cc = _market(s >> 8);
        // now and then the market's next version first: the step acts in the version before it (its orders rest on)
        if ((s >> 240) % 10 == 0) _fuzzVersion(r, cc, s >> 241);
        // a third of the time one of the market's older versions, if it has one
        if ((s >> 200) % 3 == 0) cc = _older(cc, s >> 202);
        uint32 pos = uint32((s >> 16) % 12);
        uint256 tick = _mid(cc) + S * ((s >> 24) % 9) - 4 * S;
        uint256 amount = _amt(cc, s >> 32);
        uint256 action = (s >> 96) % 20;
        if (action < 4) {
            // under K: the current version, whichever the step names
            uint8 flags = uint8(((s >> 104) % 4) << 4) | uint8((s >> 108) % 3) * 2;
            _do(who, _placeData(cc, OloOps.placeW(tick < _mid(cc), tick, amount, pos, flags)));
        } else if (action < 8) {
            // the maker's own order, in this version or another market's current one: cancel (4), claim one with
            // fills (5, 6), modify (7; refused in an older version)
            bool found;
            uint32 own;
            for (uint256 i; i < 4 && !found; ++i) {
                if (i != 0) cc = _market(i == 1 ? 0 : i == 2 ? 4 : i == 3 ? 6 : 9);
                (found, own) = _own(cc, who, s >> 104, action == 5 || action == 6);
            }
            if (!found) return;
            tick = _mid(cc) + S * ((s >> 24) % 9) - 4 * S;
            amount = _amt(cc, s >> 32);
            uint8 flags = uint8((s >> 112) % 4) * 2;
            if (action == 4) _do(who, _cancelData(cc, own, flags));
            else if (action < 7) _do(who, _claimData(cc, own, flags));
            else _do(who, _modifyData(cc, OloOps.modifyW(own, tick, amount, flags)));
        } else if (action < 10) {
            // header entries 0 (the fixture market, or an older version of it) and 1, each its K half the time when
            // current; no PLACE or MODIFY under an older version's C (MarketFrozen: the whole stream reverts)
            MarketWord m0 = (s >> 210) % 3 == 0 ? _older(c, s >> 212) : c;
            MarketWord m1 = _market(4 + (s >> 104) % 6);
            if ((s >> 220) % 3 == 0) m1 = _older(m1, s >> 222);
            uint256 older = (_current(m0) ? 0 : 1) | (_current(m1) ? 0 : 2);
            bytes memory hdr = _hdr(_hw(m0, s >> 230), _hw(m1, s >> 231));
            bytes memory data = bytes.concat(hdr, _randomOps(who, m0, m1, older, s >> 112));
            _do(who, abi.encodeCall(book.multicall, (uint8((s >> 120) % 3) * 2, data)));
        } else if (action < 12) {
            _fuzzBatch(r, s);
        } else if (action < 17) {
            _fuzzTake(r, s, cc);
        } else if (action < 18) {
            _fuzzPoke(r, s);
        } else {
            _fuzzAdmin(r, s);
        }
    }

    /// `from` moved by `d`: up, or down when it is at least `d`.
    function _stepped(uint256 from, uint256 d, bool up) internal pure returns (uint256) {
        return up || from < d ? from + d : from - d;
    }

    /// One of `who`'s live orders in positions 0-11 of market `cc` (with fills, if asked), picked by `s`.
    function _own(MarketWord cc, address who, uint256 s, bool withFills) internal view returns (bool, uint32) {
        uint32[12] memory hits;
        uint256 n;
        for (uint32 q; q < 12; ++q) {
            (uint256 t,, uint256 filled,, address owner) = book.orderOf(cc, q);
            if (t == 0 || owner != who) continue;
            if (withFills && filled == 0) continue;
            hits[n++] = q;
        }
        if (n == 0) return (false, 0);
        return (true, hits[s % n]);
    }

    /// The owner changes `cc`'s market's share or fee (up or down by up to 10,000 ppm, 0 to 2 positions warmed): the
    /// market's next version, the C before joining `olderC`. A change the book refuses (NoChange, a fee past
    /// 500,000) is skipped.
    function _fuzzVersion(Run memory r, MarketWord cc, uint256 s) internal {
        uint32 id = cc.marketId();
        MarketWord before = book.configOf(id);
        bytes memory data = s & 1 == 0
            ? abi.encodeCall(book.setMarketMakerShare, (id, uint48((s >> 1) % 10_001)))
            : abi.encodeCall(
                book.setMarketFee,
                (
                    id,
                    uint24(_stepped(before.feePpm(), 1 + (s >> 1) % 10_000, (s >> 20) & 1 == 0)),
                    uint64((s >> 21) % 3)
                )
            );
        if (_do(r.owner, data)) {
            olderC.push(before);
            _refresh();
        }
    }

    /// Whether `x` is its market's current version.
    function _current(MarketWord x) internal view returns (bool) {
        return MarketWord.unwrap(book.configOf(x.marketId())) == MarketWord.unwrap(x);
    }

    /// The owner's calls (shares at each level, fee floors, a fee version of any market, collectFees, the fee
    /// recipient, a handover) and public warming. A floor or a fee steps up or down by 100, by 10,000 (the most one
    /// call moves it) or by 10,001 (FeeStepTooLarge: refused, skipped), from the floor the setter moves or the market's
    /// fee. A fee or share change the book takes makes the market's next version: the C before joins `olderC`.
    function _fuzzAdmin(Run memory r, uint256 s) internal {
        uint256 a = (s >> 104) % 12;
        if (a >= 9) {
            address[4] memory tk = [address(base), address(quote), address(weth), address(big)];
            (address x, address y) = (tk[(s >> 108) % 4], tk[(s >> 110) % 4]);
            bool set = (s >> 112) % 4 != 0;
            uint256 v = s >> 116;
            uint256 d = [uint256(100), 10_000, 10_001][(v >> 40) % 3];
            bool up = (v >> 42) & 1 == 0;
            if (a == 9) {
                _do(r.owner, abi.encodeCall(book.setGlobalMakerShare, (uint24(v % 10_001))));
                _do(r.owner, abi.encodeCall(book.setPairMakerShare, (x, y, set ? uint40(v % 10_001) : 0, set)));
            } else if (a == 10) {
                (uint24 meets, uint24 global,,,,) = book.pairDefaultsOf(x, y);
                _do(r.owner, abi.encodeCall(book.setGlobalFeeFloor, (uint32(_stepped(global, d, up)))));
                (meets,,,,,) = book.pairDefaultsOf(x, y);
                _do(
                    r.owner, abi.encodeCall(book.setPairFeeFloor, (x, y, set ? uint32(_stepped(meets, d, up)) : 0, set))
                );
            } else {
                uint32 id = uint32(1 + v % book.marketCount());
                MarketWord before = book.configOf(id);
                uint256 to = _stepped(before.feePpm(), d, up);
                if (_do(r.owner, abi.encodeCall(book.setMarketFee, (id, uint24(to), uint64((v >> 33) % 3))))) {
                    olderC.push(before);
                    _refresh();
                }
            }
            return;
        }
        if (a < 3) {
            uint32[3] memory ids = [m, m2, mw];
            uint32 id = ids[(s >> 108) % 3];
            MarketWord before = book.configOf(id);
            if (_do(r.owner, abi.encodeCall(book.setMarketMakerShare, (id, uint48((s >> 112) % 10_001))))) {
                olderC.push(before);
                _refresh();
            }
        } else if (a == 3) {
            _do(r.owner, abi.encodeCall(book.collectFees, (book.tokenAddr(baseId + (s >> 108) % 4))));
        } else if (a == 4) {
            _do(r.owner, abi.encodeCall(book.setFeeRecipient, ((s >> 108) & 1 == 0 ? FEE : address(this))));
        } else if (a == 5) {
            address next = r.owner == address(this) ? NEXT_OWNER : address(this);
            if (_do(r.owner, abi.encodeCall(book.transferOwnership, (next)))) {
                if (_do(next, abi.encodeCall(book.acceptOwnership, ()))) r.owner = next;
            }
        } else if (a == 6) {
            _do(taker, abi.encodeCall(book.warmPool, (uint32(1 + (s >> 108) % 4), uint32((s >> 112) % 16), 4)));
        } else {
            // a maker's withdrawal: of 0, to its wallet or to another's
            address who = r.mk[(s >> 108) % 3];
            address token = book.tokenAddr(baseId + (s >> 112) % 4);
            uint256 amount = (s >> 116) % 2 == 0 ? 0 : 1 + (s >> 120) % 1e6;
            address to = (s >> 160) % 2 == 0 ? who : OTHER;
            _do(who, abi.encodeCall(book.withdrawTo, (token, amount, to)));
        }
    }

    /// A batch operation on one of the maker's slots 0-1 of the fixture or the WETH market (a third of the time in one
    /// of its older versions: a post rests in the current one, a replace or a modify is refused): a post or a replace
    /// (a post when nothing is live), a modify, a cancel or a claim.
    function _fuzzBatch(Run memory r, uint256 s) internal {
        address who = r.mk[s % 3];
        MarketWord cc = (s >> 100) & 1 == 0 ? c : cw;
        if ((s >> 190) % 3 == 0) cc = _older(cc, s >> 192);
        uint16 sl = uint16((s >> 101) % 2);
        uint256 w = _slotWord(cc, who, sl);
        uint8 op = uint8((s >> 102) % 5);
        uint8 flags = uint8((s >> 184) % 4) * 2;
        uint256[3] memory p;
        if (op <= OloOps.REPLACE || _liveOf(w) == 0) {
            p = _fuzzLadder(cc, op == OloOps.REPLACE ? op : OloOps.POST, sl, flags, s >> 104);
        } else if (op == OloOps.MODIFY) {
            p = _fuzzModify(cc, sl, flags, w, s >> 104);
        } else {
            p = OloOps.maskW(op, sl, flags, op == OloOps.CANCEL ? uint8(1 + (s >> 104) % 15) : 0);
        }
        _do(who, _mbData(cc, p));
    }

    /// A small take of a maker's slot on the side it rests on: slots collect partial fills.
    function _fuzzPoke(Run memory r, uint256 s) internal {
        address who = r.mk[(s >> 100) % 3];
        MarketWord cc = (s >> 102) & 1 == 0 ? c : cw;
        uint16 sl = uint16((s >> 103) % 2);
        uint256 w = _slotWord(cc, who, sl);
        bool buy = w & 1 == 0; // an ask slot: a buy fills it
        bytes memory g = _slotGroup(who, sl, w, buy, s >> 104, cc);
        if (g.length == 0) return;
        uint256 amount = 1 + (s >> 112) % (_amt(cc, s >> 140) / 2 + 1);
        _do(taker, _takeData(cc, OloOps.takeW(buy, amount, uint8((s >> 180) % 2)), OloOps.batchList(g)));
    }

    /// The groups a take on side `buy` names of every maker's slots 0-1 on `cc`: a group a slot (now and then one a
    /// sub-order, highest index first, the slot named again by each), a slot on the taker's side now and then too.
    function _fuzzGroups(Run memory r, uint256 s, MarketWord cc, bool buy) internal view returns (bytes memory groups) {
        for (uint256 i; i < 6; ++i) {
            address who = r.mk[i / 2];
            uint16 sl = uint16(i % 2);
            uint256 w = _slotWord(cc, who, sl);
            uint256 h = uint256(keccak256(abi.encode(s, i)));
            if ((w & 1 == 0) != buy && h % 5 != 0) continue;
            bytes memory g = _slotGroup(who, sl, w, buy, h >> 8, cc);
            if (g.length == 0) continue;
            if ((h >> 4) % 3 != 0) {
                groups = bytes.concat(groups, g);
                continue;
            }
            // one group a named sub-order, in reverse: the group's ticks are 4 bytes each from byte 23, in index order
            uint8 mask = uint8(g[22]);
            uint256 end = g.length;
            for (uint256 j = 4; j > 0; --j) {
                if ((mask >> (j - 1)) & 1 == 0) continue;
                end -= 4;
                uint256 t = uint32(bytes4(bytes.concat(g[end], g[end + 1], g[end + 2], g[end + 3])));
                groups = bytes.concat(groups, OloOps.slotGroupAt(who, sl, uint8(1 << (j - 1)), t));
            }
        }
    }

    /// A take over positions 0-11 of the version `cc` names (now and then an entry one tick stale, which skips its
    /// order) and, on the fixture and the WETH market, the makers' slots there (`_fuzzGroups`); base or quote mode,
    /// sometimes in wallet mode, fill-or-kill, or a takeThenRest (base mode: its fills in that version, its rest in the
    /// current one).
    function _fuzzTake(Run memory r, uint256 s, MarketWord cc) internal {
        bool buy = (s >> 100) & 1 == 1;
        bytes memory ids;
        for (uint32 q; q < 12; ++q) {
            (uint256 t, uint256 open,,,) = book.orderOf(cc, q);
            if (open == 0) continue;
            if (uint256(keccak256(abi.encode(s, q))) % 5 == 0) t = buy ? t - 1 : t + 1; // stale: skipped
            ids = bytes.concat(ids, OloOps.poolEntry(q, t));
        }
        bytes memory pool = ids.length == 0 ? bytes("") : OloOps.poolList(ids);
        bytes memory list = pool;
        if (_is(cc, c) || _is(cc, cw)) {
            bytes memory groups = _fuzzGroups(r, s, cc, buy);
            if (groups.length != 0) {
                // the pool first, the batches first, or the batches alone
                uint256 order = (s >> 190) % 3;
                bytes memory batches = OloOps.batchList(groups);
                list = order == 0 ? bytes.concat(pool, batches) : order == 1 ? bytes.concat(batches, pool) : batches;
            }
        }
        if ((s >> 144) % 4 == 0) {
            uint256 limit = buy ? _mid(cc) + 10 * S : _mid(cc) - 10 * S; // a maker tick: the rest lands there
            uint256 amount = _amt(cc, s >> 104) * 2;
            uint256 p = OloOps.restW(
                buy, amount, limit, uint8((s >> 140) % 2) | uint8(((s >> 148) % 8) << 4), uint32((s >> 152) % 12)
            );
            _do(taker, _restData(cc, p, list));
        } else if (list.length != 0) {
            _do(taker, _takeData(cc, _fuzzTakeW(cc, buy, s >> 104), list));
        }
    }

    /// A random stream over the versions `m0` (index 0) and `m1` (1), positions 0-11: places with or without probe
    /// bits (or the stream's previous PLACE again), cancels, claims and modifies of `who`'s own orders when it has
    /// some, deposits and withdrawals. On an entry `older` names (bit ci: an older version's C) a CANCEL or a CLAIM of
    /// `who`'s order there, or a deposit when it has none.
    function _randomOps(address who, MarketWord m0, MarketWord m1, uint256 older, uint256 seed)
        internal
        view
        returns (bytes memory ops)
    {
        uint256 n = 2 + seed % 5;
        bytes memory last;
        for (uint256 i; i < n; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint8 ci = uint8(seed % 2);
            MarketWord cc = ci == 0 ? m0 : m1;
            uint32 pos = uint32((seed >> 8) % 12);
            uint256 tick = _mid(cc) + S * ((seed >> 16) % 9) - 4 * S;
            uint256 amount = _amt(cc, seed >> 24);
            uint256 kind = i == 0 ? 0 : (seed >> 60) % 9;
            // under an older version's C a CANCEL or a CLAIM (a PLACE or MODIFY there: MarketFrozen)
            if ((older >> ci) & 1 == 1) kind = 4 + (seed >> 60) % 2;
            if (kind >= 4 && kind <= 6) {
                (bool found, uint32 own) = _own(cc, who, seed >> 64, kind == 5);
                if (found) pos = own;
                else kind = 7;
            }
            bytes memory op;
            if (kind <= 1) {
                op = OloOps.placeProbe(ci, tick, tick < _mid(cc), amount, pos, uint8(i == 0 ? 7 : (seed >> 72) % 4));
                last = op;
            } else if (kind == 2 && last.length != 0) {
                op = last;
            } else if (kind == 3) {
                op = OloOps.place(ci, tick, tick < _mid(cc), amount, pos); // no probes: a busy position reverts it
            } else if (kind == 4) {
                op = OloOps.cancel(ci, pos);
            } else if (kind == 5) {
                op = OloOps.claim(ci, pos);
            } else if (kind == 6) {
                op = OloOps.modify(ci, pos, tick, amount);
            } else if (kind == 7) {
                op = OloOps.deposit(baseId + (seed >> 80) % 4, uint128(1 + (seed >> 88) % 1e6));
            } else {
                op = OloOps.withdraw(baseId + (seed >> 80) % 4, uint128(1 + (seed >> 88) % 1e6));
            }
            ops = bytes.concat(ops, op);
        }
    }

    /// Per-sub-order sides, bit 3 refused, a 100% fee, the listing word, a proprietary listing and a flash
    /// the indexer accepts without moving a balance.
    function test_replay_sides_fee_listing_word_and_flash() public {
        _setUpRecorded();
        address z = _subMaker();
        uint256[4] memory orders = [_o(T - 10 * S, LOT), _o(T + 10 * S, LOT), uint256(0), 0];
        _mb(z, c, OloOps.withSides(OloOps.batchW(OloOps.POST, false, 40, 0, 0, orders), 0x1));
        (uint256 word,) = book.batchOf(c, z, 40);
        assertEq((word >> 246) & 0xf, 0x1, "sub-order 0 stored as the bid");

        uint256[3] memory oldBit = OloOps.batchW(OloOps.POST, true, 41, 0, 0, [_o(T, LOT), 0, 0, 0]);
        oldBit[0] |= 1 << 3;
        _refusedBy(z, _mbData(c, oldBit), IOloBookBase.BadBatch.selector);

        assertEq(OloListings.marketIdOf(book, address(base), address(quote), 50, _sigFigs(), 1, false), m);

        MockERC20 extra = new MockERC20("Extra", "EXT", 6);
        _do(
            address(this),
            abi.encodeCall(book.listMarketQuote, (address(extra), address(quote), 1_000_000, _sigFigs(), 1, 0))
        );
        uint32 id = book.marketCount();
        assertEq(OloListings.marketIdOf(book, address(extra), address(quote), 1_000_000, _sigFigs(), 1, false), id);
        MarketWord cc = book.configOf(id);
        extra.mint(z, 1e24);
        extra.mint(taker, 1e24);
        vm.startPrank(z);
        extra.approve(address(book), type(uint256).max);
        book.deposit(address(extra), 1e18);
        vm.stopPrank();
        vm.startPrank(taker);
        extra.approve(address(book), type(uint256).max);
        book.deposit(address(extra), 1e18);
        vm.stopPrank();
        _flush();
        _must(z, abi.encodeCall(IOloBookCore.place, (OloOps.key(cc), OloOps.placeW(true, T, LOT, 70, 0))));
        _refusedBy(
            taker,
            abi.encodeCall(
                IOloBookCore.take,
                (
                    OloOps.key(cc),
                    OloOps.poolList(OloOps.poolEntry(70, T)),
                    OloOps.tagW(cc, OloOps.quoteW(false, 1e12, 0))
                )
            ),
            IOloBookBase.SellBelowFee.selector
        );

        MockERC20 prop = new MockERC20("Prop", "PROP", 6);
        NopPolicy policy = new NopPolicy();
        _do(address(this), abi.encodeCall(book.setProprietaryListingAllowed, (address(this), true)));
        _do(
            address(this),
            abi.encodeCall(
                book.listMarketQuoteProprietary, (address(prop), address(quote), 300, _sigFigs(), 1, 0, address(policy))
            )
        );
        assertEq(
            OloListings.marketIdOf(book, address(prop), address(quote), 300, _sigFigs(), 1, true), book.marketCount()
        );

        ReplayNopFlash nop = new ReplayNopFlash();
        _flush();
        _snap();
        nop.go(address(book), address(base), 1);
        checking = true;
        _ixApplyLogs(address(book), vm.getRecordedLogs());
        checking = false;
        assertGt(ixFlashes, 0, "Flash is indexed and moves no balance");
        _ixVerify();
    }

    // ------------------------------------------------------------------ the router's and the native edges

    /// One transaction (a contract making both calls): a route sells base for quote into the router's account, buys
    /// WETH with part of it, keeps 100,000 quote and gives the rest back to its sender (the router's first withdrawal),
    /// then a sweep of quote withdraws the 100,000 to the fee recipient (its second). The sweep's Swept is matched to
    /// its own Withdraw, not to both (4.5), and the replay matches the chain.
    function test_replay_a_refund_then_a_sweep_in_one_transaction() public {
        _setUpRecorded();
        Artifacts.requireRouter(Artifacts.ROUTER_ART);
        address r = vm.deployCode(Artifacts.ROUTER_ART, abi.encode(address(book), address(0)));
        _ixSetRouter(r);
        address mk = _subMaker();
        uint32 pb = _pos();
        vm.startPrank(mk);
        book.place(OloOps.key(c), OloOps.placeW(true, T, 10 * LOT, pb, 0));
        book.place(OloOps.key(cw), OloOps.placeW(false, TW, 1e18, 3, 0)); // a warmed position of cw
        vm.stopPrank();
        RouteThenSweep batcher = new RouteThenSweep();
        base.mint(address(batcher), 10 * LOT);
        bytes memory l0 = OloOps.poolList(OloOps.poolEntry(pb, T));
        bytes memory l1 = OloOps.poolList(OloOps.poolEntry(3, TW));
        uint256 keep = 100_000;
        bytes memory hops = bytes.concat(
            // sell LOT base for quote, into the router's account; it keeps up to `keep` of what is left
            abi.encodePacked(
                MarketWord.unwrap(c), OloOps.fokW(false, LOT, 0, 0) | 1 << 198, uint112(keep), uint16(l0.length), l0
            ),
            // buy 1e14 WETH wei with part of it, to the recipient (the sender)
            abi.encodePacked(
                MarketWord.unwrap(cw), OloOps.fokW(true, 1e14, 0, 0) | 1 << 199, uint112(0), uint16(l1.length), l1
            )
        );
        bytes memory route =
            abi.encodeCall(IOloRouter.swapRoute, (LOT | (uint256(1e14) << 128), uint256(block.timestamp) << 160, hops));
        _flush();
        batcher.run(r, address(base), route, address(quote));
        uint256 swept = quote.balanceOf(book.feeRecipient());
        _flush();
        assertEq(book.balanceOf(book.tokenId(address(quote)), r), 0, "the sweep emptied the router's account");
        assertGt(quote.balanceOf(address(batcher)), 0, "the leftover went back to the sender");
        assertEq(ixPath[P_SWAP_REFUND], 1, "a leftover given back");
        assertEq(ixPath[P_SWEPT_ACCOUNT], 1, "a sweep of the router's account");
        assertEq(ixSweeps, 1);
        assertGe(swept, keep, "the fee recipient got the kept quote");
        _ixVerify();
    }

    /// Native currency forced into the book (a SELFDESTRUCT's, by no log) beside the listing fees: the replay's native
    /// total is at most the book's balance, and collectFees(address(0)) pays out the whole balance, at least the
    /// listing fees (5.2, FeesCollected).
    function test_replay_native_forced_into_the_book() public {
        _setUpRecorded();
        _must(address(this), abi.encodeCall(book.setFeeRecipient, (FEE)));
        uint256 lf = 0.01 ether;
        _must(address(this), abi.encodeCall(book.setCurrentListingFee, (uint80(lf))));
        MockERC20 listed = new MockERC20("Listed", "LST", 6);
        _mustPay(
            address(this),
            lf,
            abi.encodeCall(book.listMarketQuote, (address(listed), address(quote), 50, _sigFigs(), 1, 0))
        );
        assertEq(ixNativeFees, lf);
        new ReplayForcer{value: 7}(address(book));
        _flush();
        assertEq(address(book).balance, lf + 7, "7 wei forced in beside the listing fee");
        _ixVerify();
        uint256 fee0 = FEE.balance;
        _must(address(0xC0), abi.encodeCall(book.collectFees, (address(0))));
        assertEq(FEE.balance - fee0, lf + 7, "the whole balance, the forced wei included");
        assertEq(ixNativeFees, 0);
        assertEq(address(book).balance, 0);
        _ixVerify();
    }
}

/// One transaction of a route that leaves a leftover, then a sweep of the same token: a contract making both calls.
contract RouteThenSweep {
    function run(address router, address tokenIn, bytes calldata route, address sweepToken) external {
        MockERC20(tokenIn).approve(router, type(uint256).max);
        (bool ok, bytes memory ret) = router.call(route);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        IOloRouter(router).sweepToFees(sweepToken);
    }
}

/// Native currency forced into `to` by SELFDESTRUCT, which runs no code of the recipient and logs nothing.
contract ReplayForcer {
    constructor(address to) payable {
        selfdestruct(payable(to));
    }
}

/// A flash whose callback does nothing. The book's debit is the repayment.
contract ReplayNopFlash is IOloFlashCallback {
    function go(address book_, address token, uint256 amount) external {
        IOloBook(book_).flash(token, amount, "");
    }

    function oloFlashCallback(address, uint256, bytes calldata) external {}
}

/// The replay at 5 significant figures: every maker tick a multiple of 10.
contract OloReplayFull5Test is OloReplayFullTest {
    function _sigFigs() internal pure override returns (uint8) {
        return 5;
    }
}

/// At 4: every 100th tick.
contract OloReplayFull4Test is OloReplayFullTest {
    function _sigFigs() internal pure override returns (uint8) {
        return 4;
    }
}

/// At 3: every 1000th tick.
contract OloReplayFull3Test is OloReplayFullTest {
    function _sigFigs() internal pure override returns (uint8) {
        return 3;
    }
}
