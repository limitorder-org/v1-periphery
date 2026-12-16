// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetRouter} from "./DevnetRouter.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {BatchView} from "olobook/test/BatchView.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The scenario's markets and orders: the listings at each level of maker share, the funded and approved
/// accounts, then pool orders, take modes, multicall streams, batch slots, BIG's long amounts and the spaced markets,
/// through every call path of OLO_INDEXING 4.3.
abstract contract DevnetScenario is DevnetRouter {
    /// Lists the markets (token ids, in order: WETH, USDC, WBTC, USDT, BIG: only listings register tokens) at each
    /// level of maker share: 1-3 at the global share the book deploys at (0: the protocol takes the whole fee), 4 and 5
    /// at a global share set after them, 6 at its pair's share (WETH/USDC, named quote first), 7 at its pair's share of
    /// 0 (set: not "none"); the last two after a listing fee is set, which they pay. Each listing writes version 1,
    /// its share in C (OLO_INDEXING 1.1). Every fee meets the global floor the book was born with (50 ppm, before any
    /// setter: 49 is FeeTooLow), 3 and 5 at it. Then it funds every maker and taker (wallet and book account) and
    /// approves the book.
    function _fundAndList() internal {
        (, uint24 born,,,,) = book.pairDefaultsOf(address(0), address(1));
        require(born == DEVNET_FEE_FLOOR, "devnet: the book born with the devnet's global fee floor");
        bytes memory below = _listing(address(usdt), address(usdc), DEVNET_FEE_FLOOR - 1, 6);
        _refused(D, below, IOloBookBase.FeeTooLow.selector, "a fee below the floor the book was born with");
        _as(D);
        book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 64);
        // the router reads the registry id this first listing of WETH gave it
        _deployRouter(vm.envOr("ROUTER_ARTIFACT", string("")));
        _as(D);
        book.listMarketQuote(address(wbtc), address(usdc), 500, 6, 1e6, 32);
        _as(D);
        book.listMarketQuote(address(usdt), address(usdc), 50, 6, 1, 32);
        _as(D);
        book.setGlobalMakerShare(9_000); // the share the next listings start with
        _as(D);
        book.listMarketQuote(address(weth), address(usdc), 1_000, 5, 10e6, 0);
        _as(T3);
        book.warmPool(WETH_USDC_5, 0, 64);
        _as(D);
        book.listMarketQuote(address(big), address(usdc), 50, 6, 0, 32);
        _as(D);
        book.setPairMakerShare(address(usdc), address(weth), 6_000, true); // the pair's own, either token order
        _as(D);
        book.setCurrentListingFee(LISTING_FEE); // ListingFeeSet; every later listing pays it
        _as(T3); // anyone lists, paying the fee
        book.listMarketQuote{value: LISTING_FEE}(address(weth), address(usdc), 300, 4, 1e6, 16);
        _as(D);
        book.setPairMakerShare(address(wbtc), address(usdc), 0, true); // 0 set
        _as(D);
        book.listMarketQuote{value: LISTING_FEE}(address(wbtc), address(usdc), 500, 3, 1e6, 16);
        require(address(book).balance == 2 * uint256(LISTING_FEE), "the listing fees, held by the book");
        require(book.tokenId(address(big)) == bigId && book.tokenCount() == idBase + N_TOKENS, "token ids");
        _cfgs();
        uint16[8] memory share = [0, 0, 0, 0, 9_000, 9_000, 6_000, 0];
        for (uint32 id = 1; id <= WBTC_USDC_3; ++id) {
            require(cfg[id].version() == 1 && cfg[id].makerBps() == share[id], "devnet: a listing's C: version 1");
            (uint16 bps, bool listed, bool current) = book.makerShareOf(OloOps.key(cfg[id]));
            require(listed && current && bps == share[id], "devnet: a listing's share: the pair's, else the global");
        }
        address[4] memory minted = [address(usdc), address(wbtc), address(usdt), address(big)];
        // 10M USDC, 100 WBTC, 10M USDT, 1e10 BIG ($10M)
        uint256[4] memory amounts = [uint256(1e13), 1e10, 1e13, 1e34];
        for (uint256 i; i <= T3; ++i) {
            for (uint256 t; t < 4; ++t) {
                _as(D);
                MockERC20(minted[t]).mint(a[i], amounts[t]);
            }
        }
        for (uint256 i = M1; i <= T3; ++i) {
            _as(i);
            weth.deposit{value: 1_000 ether}();
            _approveAll(i, address(book));
            _as(i);
            book.deposit(address(usdc), 5e12);
            _as(i);
            book.deposit(address(usdt), 5e12);
            _as(i);
            book.deposit(address(wbtc), 5e9);
            _as(i);
            book.deposit(address(weth), 500 ether);
            _as(i);
            book.deposit(address(big), 5e33);
        }
    }

    /// A modify that keeps its order (its tick and open amount) on USDT/USDC at the deployed share 0, by a maker
    /// whose USDC account is empty (OLO_INDEXING 3, the worked numbers): three bids of 10,000,001 at U - 3 (P
    /// 0.999997), escrowed from the wallet (quoteUp, 9,999,971 each), each sold 4,000,000 (fee 199 each, the pot's
    /// whole at share 0); then the pool `modify`, a multicall MODIFY and a batch modify, each to (U - 3, 6,000,001) at
    /// flags 0, pay the fills and move no escrow: the USDC account stays empty, the base account gains 4,000,000
    /// each, the pot 199 each. Without fills each is NoChange (tried before the sells). The three orders stay in
    /// USDT/USDC's version 1 when `_setShares` makes version 2.
    function _keptScenario() internal {
        uint32 m = USDT_USDC;
        uint256 t = U - 3;
        uint256 all = book.balanceOf(usdcId, a[M4]);
        _as(M4);
        book.withdraw(address(usdc), all);
        _place(M4, m, true, t, 10_000_001, 200, SettleFlags.WALLET);
        _place(M4, m, true, t, 10_000_001, 201, SettleFlags.WALLET);
        _mb(M4, m, OloOps.batchW(OloOps.POST, true, 200, SettleFlags.WALLET, 0, [_o(t, 10_000_001), 0, 0, 0]));
        bytes4 noChange = IOloBookBase.NoChange.selector;
        bytes memory hdr = _hdr(cfg[m], cfg[WETH_USDC]);
        uint256[3] memory keep = OloOps.batchW(OloOps.MODIFY, true, 200, 0, 0x1, [_o(t, 10_000_001), 0, 0, 0]);
        _refused(M4, _modifyData(cfg[m], OloOps.modifyW(200, t, 10_000_001, 0)), noChange, "kept");
        _refused(
            M4,
            abi.encodeCall(IOloBookCore.multicall, (0, bytes.concat(hdr, OloOps.modify(0, 201, t, 10_000_001)))),
            noChange,
            "a MODIFY op kept, no fills"
        );
        _refused(M4, OloOps.batchCalldata(IOloBookCore.manageBatchSubs.selector, cfg[m], keep), noChange, "a sub-order");
        _take(T1, m, false, 4_000_000, 0, _ids(200, t));
        _take(T1, m, false, 4_000_000, 0, _ids(201, t));
        _take(T1, m, false, 4_000_000, 0, OloOps.batchList(_g(M4, 200, 0x1, [t, 0, 0, 0])));
        uint256 base0 = book.balanceOf(usdtId, a[M4]);
        uint256 pot0 = book.balanceOf(usdcId, address(0));
        _modify(M4, m, 200, t, 6_000_001, 0);
        _mc(M4, 0, bytes.concat(hdr, OloOps.modify(0, 201, t, 6_000_001)));
        _mb(M4, m, OloOps.batchW(OloOps.MODIFY, true, 200, 0, 0x1, [_o(t, 6_000_001), 0, 0, 0]));
        require(book.balanceOf(usdcId, a[M4]) == 0, "devnet: a kept modify moves no escrow: the account stays empty");
        require(book.balanceOf(usdtId, a[M4]) == base0 + 12_000_000, "devnet: the fills paid, 4,000,000 each");
        require(book.balanceOf(usdcId, address(0)) == pot0 + 597, "devnet: the pot, 199 each at share 0");
        (, uint256 set) = _slotOf(m, M4, 200);
        require(BatchView.baseOf(set, 0) == 6_000_001 && _open(m, 200) == 6_000_001, "devnet: kept, resting on");
        _as(M4);
        book.deposit(address(usdc), 5e12);
    }

    /// Each market's own share: its version 2 (OLO_INDEXING 1.1), where the orders placed from here rest; the orders of
    /// version 1 settle at its share, 0.
    function _setShares() internal {
        _setShare(D, WETH_USDC, 7_000);
        _setShare(D, WBTC_USDC, 5_000);
        _setShare(D, USDT_USDC, 8_000);
        _setShare(D, BIG_USDC, 7_500);
        (uint16 bps, bool listed, bool current) = book.makerShareOf(vers[USDT_USDC][0]);
        require(bps == 0 && listed && !current, "devnet: makerShareOf an older version's C: (0, true, false)");
    }

    /// The extension called directly (OLO_INDEXING 4: it acts on its own storage, which the book never reads, and its
    /// permissionless entries log from its own address): its first listing is WETH/USDC as the book's market 1, so its
    /// registry numbers the tokens and the market alike and its MarketListed carries market 1's very C and id
    /// (`_summary` checks it; its own owner is zero, so its admin entries revert, the book's owner's
    /// setCurrentListingFee on it NotOwner, and its own listing fee stays 0: it is sent no value, and a wei is
    /// BadListingFee, both refusals tried on a snapshot), then a warmPool of its market 1, a collectFees of a token its
    /// listing registered (its empty pot) and of the native currency (its balance, 0). Indexers take the book's logs
    /// only.
    function _decoys() internal {
        require(IOwned2Step(ext).owner() == address(0), "devnet: the extension's own owner is zero");
        bytes memory fee = abi.encodeCall(IOloBookExt.setCurrentListingFee, (1));
        _refusedAt(D, ext, 0, fee, abi.encodePacked(IOwned2Step.NotOwner.selector), "the extension's listing fee");
        bytes memory listing =
            abi.encodeCall(IOloBookExt.listMarketQuote, (address(weth), address(usdc), 300, 6, 1e6, 2));
        _refusedAt(T2, ext, 1, listing, abi.encodePacked(IOloBookBase.BadListingFee.selector), "a wei to the extension");
        _as(T2);
        IOloBookExt(ext).listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 2);
        _as(T2);
        IOloBookExt(ext).warmPool(1, 10, 2);
        _as(T2);
        IOloBookExt(ext).collectFees(address(usdc));
        _as(T2);
        IOloBookExt(ext).collectFees(address(0));
    }

    /// Pool orders on WETH/USDC (q 8 to 10: a unit is 1e8 to 1e10 wei): places (probing, wallet- and auto-funded, a
    /// never-written position), takes both ways in account and wallet mode, fill-or-kill, a take that fills nothing,
    /// takeThenRest (resting after fills by account and by wallet, with nothing filled, filling all, and a remainder
    /// below minQuote that does not rest), and the claim, cancel and modify paths with and without fills, fully filled
    /// orders and a filled bid included, in each settle mode.
    function _poolScenario() internal {
        uint32 m = WETH_USDC;
        _as(M1);
        (uint256 orderId,) = book.place(OloOps.key(cfg[m]), OloOps.placeW(false, E + 1_000, 1e18, 0, 0));
        require(orderId == OloOps.tagW(cfg[m], 0), "pos 0: the order id, the version's tag over its position");
        require(_place(M2, m, false, E + 2_000, 1e18, 0, 0x40) == 1, "probed from 0 to 1");
        _place(M1, m, true, E - 1_000, 0.8e18, 2, 0);
        _place(M2, m, true, E - 2_000, 0.5e18, 3, SettleFlags.WALLET); // escrow from the wallet
        _place(M3, m, false, E + 3_000, 0.2e18, 4, SettleFlags.AUTO); // escrow from the account first
        _place(M4, m, false, E + 4_000, 0.16e18, 5, SettleFlags.WALLET | SettleFlags.AUTO);
        _place(M1, m, false, E + 1_200, 0.3e18, 1_000, 0); // a never-written position
        require(_take(T1, m, true, 1.2e18, 0, _ids(0, E + 1_000, 1, E + 2_000)) == 1.2e18, "0 in full, 1 in part");
        require(_take(T1, m, true, 1e17, 0, _ids(0, E + 1_000)) == 0, "a stale entry: no fill, no Take");
        require(_take(T3, m, false, 0.5e18, OloOps.WALLET, _ids(2, E - 1_000)) == 0.5e18, "a wallet-mode sell");
        require(_take(T2, m, false, 0.5e18, OloOps.FOK, _ids(3, E - 2_000)) == 0.5e18, "fill-or-kill");
        require(_rest(T2, m, true, 1e18, E + 2_500, 0x30, 30, _ids(1, E + 2_000)) == 0.8e18, "takeThenRest fills");
        require(_open(m, 30) == 0.2e18, "and rests the rest at its limit");
        require(_rest(T3, m, false, 0.2e18, E + 3_500, OloOps.WALLET, 35, "") == 0 && _open(m, 35) == 0.2e18, "a rest");
        require(_rest(T1, m, true, 0.2e18, E + 3_600, 0, 36, _ids(35, E + 3_500)) == 0.2e18, "filled: no rest");
        _place(M4, m, false, E + 3_700, 0.6e18, 37, 0);
        require(_rest(T3, m, true, 1e18, E + 3_700, OloOps.WALLET, 38, _ids(37, E + 3_700)) == 0.6e18, "a wallet one");
        require(_open(m, 38) == 0.4e18, "fills 0.6 and rests 0.4: one pull for both");
        _place(M4, m, false, E + 3_800, 0.5e18, 39, 0);
        // 1e14 wei left, worth 0.25 USDC at the limit: below minQuote (1 USDC), it does not rest
        require(_rest(T1, m, true, 0.5e18 + 1e14, E + 3_800, 0, 40, _ids(39, E + 3_800)) == 0.5e18, "fills");
        require(_open(m, 40) == 0, "a remainder below minQuote rests nothing");
        _claim(M1, m, 0, 0); // fully filled: dead
        _claim(M1, m, 2, SettleFlags.WALLET); // part filled: keeps resting, proceeds to the wallet
        _cancel(M2, m, 1, 0); // fully filled: Claimed with nothing open, then Cancelled with 0
        _modify(M2, m, 3, E - 1_500, 0.4e18, SettleFlags.WALLET | SettleFlags.AUTO); // a fully filled bid: Claimed, then Modified
        _modify(M3, m, 4, E + 2_900, 0.24e18, 0); // no fills
        _take(T1, m, true, 0.1e18, 0, _ids(4, E + 2_900));
        _modify(M3, m, 4, E + 2_800, 0.2e18, SettleFlags.WALLET); // with fills: Claimed, then Modified
        _cancel(M4, m, 5, SettleFlags.AUTO); // no fills
        _take(T1, m, false, 0.1e18, 0, _ids(2, E - 1_000));
        _cancel(M1, m, 2, SettleFlags.WALLET | SettleFlags.AUTO); // with fills: Claimed, then Cancelled
        _place(M3, m, false, E + 7_000, 0.2e18, 26, 0);
        _take(T1, m, true, 0.08e18, 0, _ids(26, E + 7_000));
        _cancel(M3, m, 26, SettleFlags.WALLET); // Claimed (0.08), then Cancelled (0.12)
        _place(M2, m, true, E - 2_500, 0.3e18, 27, 0);
        _take(T2, m, false, 0.1e18, 0, _ids(27, E - 2_500));
        _modify(M2, m, 27, E - 2_600, 0.25e18, SettleFlags.AUTO); // a filled bid: its refund down, its new escrow up
        _take(T2, m, false, 0.05e18, 0, _ids(27, E - 2_600));
        _claim(M2, m, 27, SettleFlags.AUTO);
        _take(T2, m, false, 0.05e18, 0, _ids(27, E - 2_600));
        _claim(M2, m, 27, SettleFlags.WALLET | SettleFlags.AUTO);
    }

    /// Quote-mode takes both ways, fill-or-kill strict and with a tolerance in both modes, a take filling in two
    /// decades (USDT at 1.0 is the bottom of decade 38) with orders of q 0 and q 1 and a q 0 absorber after a q 1
    /// order.
    function _modeScenario() internal {
        uint32 m = WETH_USDC;
        _place(M1, m, false, E + 500, 2e18, 41, 0);
        _place(M2, m, true, E - 500, 2e18, 42, 0);
        _takeP(T1, m, OloOps.quoteW(true, 1_000e6, 0), _ids(41, E + 500)); // spend at most 1,000 USDC
        _takeP(T3, m, OloOps.quoteW(false, 1_000e6, OloOps.WALLET), _ids(42, E - 500)); // receive at most 1,000 USDC
        _takeP(T2, m, OloOps.fokW(true, 1e17, 0, 0), _ids(41, E + 500)); // executable: strict
        _takeP(T2, m, OloOps.fokW(false, 1e17 + 123, 0, 123), _ids(42, E - 500)); // 123 wei left, tolerated
        _takeP(T2, m, OloOps.takeW(true, 500e6, OloOps.QUOTE | OloOps.FOK, 100), _ids(41, E + 500)); // a unit (1e10) costs 25 wei
        uint32 u = USDT_USDC;
        _place(M3, u, false, U - 5, 50e6, 0, 0); // decade 37
        _place(M3, u, false, U + 5, 2e9, 1, 0); // decade 38, q 1
        _place(M4, u, false, U + 6, 5_000, 2, 0); // q 0
        bytes memory list = OloOps.poolList(
            bytes.concat(OloOps.poolEntry(0, U - 5), OloOps.poolEntry(1, U + 5), OloOps.poolEntry(2, U + 6))
        );
        require(_take(T1, u, true, 50e6 + 1_234_567_891, 0, list) == 50e6 + 1_234_567_891, "the residual absorbed");
    }

    /// Multicall streams over WETH/USDC (0) and WETH/USDC at 5 figures (1) with every op (PLACE in both markets, a
    /// probing PLACE logged where it landed and one with probe bits that lands where it names, a PLACE whose amount
    /// stores fewer wei, CANCEL, CLAIM and MODIFY with fills, DEPOSIT, WITHDRAW), one over WETH/USDC and WBTC/USDC,
    /// and a MODIFY of a fully filled order. WETH/USDC is named by its key K in the header (3.2: its current version
    /// at each op), the other markets by their current C.
    function _multicallScenario() internal {
        bytes memory hdr = _hdr(OloOps.key(cfg[WETH_USDC]), cfg[WETH_USDC_5]);
        bytes memory ops = bytes.concat(
            OloOps.place(1, E + 1_500, false, 0.2e18, 0),
            OloOps.placeProbe(1, E + 1_600, false, 0.2e18, 0, 3), // 0 busy: lands 1, logged as 1
            OloOps.place(1, E + 1_700, false, 0.2e18, 2),
            OloOps.place(0, E - 1_200, true, 1_234_567_891_234_567_891, 40), // stores 1.23456789e18 (q 10)
            OloOps.place(1, E - 1_300, true, 0.2e18, 41), // market 4's position 41
            OloOps.deposit(usdcId, 1_000e6),
            OloOps.withdraw(wethId, 1e15)
        );
        _mc(M3, 0, bytes.concat(hdr, ops));
        require(_open(WETH_USDC, 40) == 1_234_567_890e9, "toUnits of a PLACE's amount");
        require(_open(WETH_USDC_5, 1) == 0.2e18 && _open(WETH_USDC_5, 41) == 0.2e18, "ops");
        _take(T1, WETH_USDC_5, true, 0.3e18, 0, _ids(0, E + 1_500, 1, E + 1_600));
        _take(T2, WETH_USDC_5, false, 0.15e18, 0, _ids(41, E - 1_300));
        _take(T1, WETH_USDC, false, 1_234_567_890e9, 0, _ids(40, E - 1_200));
        ops = bytes.concat(
            OloOps.claim(1, 0), // fully filled
            OloOps.modify(1, 1, E + 1_550, 0.15e18), // part filled
            OloOps.cancel(1, 2), // no fills
            OloOps.claim(0, 40), // a fully filled bid
            OloOps.cancel(1, 41), // part filled
            OloOps.place(1, E + 1_800, false, 0.12e18, 2),
            OloOps.placeProbe(1, E + 1_900, false, 0.12e18, 3, 3) // probes, a free position: lands there, as sent
        );
        _mc(M3, SettleFlags.WALLET, bytes.concat(hdr, ops));
        ops = bytes.concat(
            OloOps.place(1, B + 500, false, 5 * L, 0),
            OloOps.place(0, E + 8_000, false, 0.05e18, 1), // WETH/USDC position 1 (dead since its cancel)
            OloOps.modify(1, 0, B + 510, 6 * L)
        );
        _mc(M4, SettleFlags.AUTO, bytes.concat(_hdr(cfg[WETH_USDC], cfg[WBTC_USDC]), ops));
        require(_open(WETH_USDC, 1) == 0.05e18 && _open(WBTC_USDC, 0) == 6 * L, "ops over two pairs");
        _place(M2, WETH_USDC, true, E - 3_000, 0.07e18, 44, 0);
        _take(T3, WETH_USDC, false, 0.07e18, 0, _ids(44, E - 3_000));
        _mc(M2, 0, bytes.concat(hdr, OloOps.modify(0, 44, E - 3_100, 0.05e18))); // a fully filled order, modified
        require(_open(WETH_USDC, 44) == 0.05e18, "modified in a stream");
        // TAKE ops lead a stream (3.2): each logs its Take (and a REST's Placed) as it runs, then the Ops event holds the
        // whole stream, the TAKE ops in it. [TAKE, PLACE]: M2 buys 0.05 of M3's ask at position 2, and rests a bid
        _mc(
            M2,
            SettleFlags.WALLET,
            bytes.concat(
                hdr,
                OloOps.takeOp(1, true, 0, 0.05e18, 0, _ids(2, E + 1_800)),
                OloOps.place(1, E + 1_000, true, 0.02e18, 61)
            )
        );
        require(_open(WETH_USDC_5, 2) == 0.07e18 && _open(WETH_USDC_5, 61) == 0.02e18, "a TAKE, then a PLACE");
        // [TAKE with REST, CANCEL]: the cancel's refund nets with the take's cost; what the list leaves rests at the limit
        _mc(
            M2,
            SettleFlags.WALLET,
            bytes.concat(
                hdr, OloOps.takeRestOp(1, true, 0, 0.15e18, E + 1_900, 62, _ids(3, E + 1_900)), OloOps.cancel(0, 44)
            )
        );
        require(
            _open(WETH_USDC_5, 3) == 0 && _open(WETH_USDC_5, 62) == 0.03e18 && _open(WETH_USDC, 44) == 0,
            "a TAKE with REST, then a CANCEL"
        );
    }

    /// Batch slots on WBTC/USDC, each step checked on the slot words (a take's skips log nothing): posts of four orders
    /// (amounts 1-3 in the amount words) into never-written slots (asks, bids from the wallet), a take of several
    /// sub-orders and two slots in one segment with a partial fill, a sub-order filled again, a modify of a sub-order
    /// with fills, of an empty index and leaving one unnamed, a modify worse and one better, a take naming them (the
    /// worse skipped alone, the better at its tick), sub-orders with nothing open and a slot on the taker's own side
    /// (skipped whole), claims (fully filled ones emptied, their bases left over; part filled kept, to the wallet), an
    /// emptied index rested again at its left-over base (the settlement word unchanged there), cancels of some and of
    /// all, a post into a used slot (bids, auto-funded), replaces with fills, flipping the side and into a
    /// never-written slot, fill-or-kill over a slot, takeThenRest with entry ticks past its limit (the limit bounds
    /// the rest only), a slot of q 1 and q 0 sub-orders; then a take mixing a pool and a slot segment on USDT/USDC.
    /// Every slot here is in the market's current version (`_versionsScenario` takes slots of an older one).
    function _batchScenario() internal {
        uint32 m = WBTC_USDC;
        _mb(M4, m, OloOps.ladderW(OloOps.POST, false, 0, 0, B + 100, 10 * L, 4, 1)); // asks B+100 .. B+103
        _mb(M3, m, OloOps.ladderW(OloOps.POST, true, 1, SettleFlags.WALLET, B - 100, 10 * L, 4, 1)); // bids B-100 .. B-103
        _mb(M4, m, OloOps.ladderW(OloOps.POST, false, 2, 0, B + 110, 5 * L, 2, 1)); // asks B+110, B+111
        bytes memory two =
            bytes.concat(_g(M4, 0, 0x3, [B + 100, B + 101, 0, 0]), _g(M4, 2, 0x3, [B + 110, B + 111, 0, 0]));
        require(_take(T1, m, true, 23 * L, 0, OloOps.batchList(two)) == 23 * L, "two slots in one segment: 10, 10, 3");
        _subIs(m, M4, 0, 0, B + 100, 0, 10 * L);
        _subIs(m, M4, 0, 1, B + 101, 0, 10 * L);
        _subIs(m, M4, 2, 0, B + 110, 2 * L, 3 * L);
        require(_take(T2, m, true, L, 0, OloOps.batchList(_g(M4, 2, 0x1, [B + 110, 0, 0, 0]))) == L, "filled again");
        _subIs(m, M4, 2, 0, B + 110, L, 4 * L);
        // slot 2: index 0 (fills) raised to 5, index 2 (empty) a new sub-order, index 1 unnamed
        _mb(M4, m, OloOps.batchW(OloOps.MODIFY, false, 2, 0, 0x5, [_o(B + 110, 5 * L), 0, _o(B + 112, 5 * L), 0]));
        _subIs(m, M4, 2, 0, B + 110, 5 * L, 0);
        _subIs(m, M4, 2, 1, B + 111, 5 * L, 0);
        _subIs(m, M4, 2, 2, B + 112, 5 * L, 0);
        // slot 0: index 2 moved worse (up), index 3 better (down)
        _mb(
            M4,
            m,
            OloOps.batchW(OloOps.MODIFY, false, 0, 0, 0xc, [uint256(0), 0, _o(B + 120, 10 * L), _o(B + 99, 10 * L)])
        );
        (uint256 bids,) = _slotOf(m, M3, 1);
        bytes memory seen =
            bytes.concat(_g(M3, 1, 0x1, [B + 200, 0, 0, 0]), _g(M4, 0, 0xf, [B + 100, B + 101, B + 102, B + 103]));
        require(_take(T1, m, true, 30 * L, 0, OloOps.batchList(seen)) == 10 * L, "the better one alone fills");
        (uint256 bidsAfter,) = _slotOf(m, M3, 1);
        require(bidsAfter == bids, "a slot on the taker's own side is skipped whole");
        _subIs(m, M4, 0, 2, B + 120, 10 * L, 0); // worse: skipped alone
        _subIs(m, M4, 0, 3, B + 99, 0, 10 * L); // better: at its own tick
        require(
            _take(T3, m, true, 2 * L, 0, OloOps.batchList(_g(M4, 2, 0x2, [uint256(0), B + 111, 0, 0]))) == 2 * L,
            "a part"
        );
        _mb(M4, m, OloOps.maskW(OloOps.CLAIM, 0, 0, 0)); // indices 0, 1, 3 fully filled: emptied, bases left over
        (uint256 w0, uint256 s0) = _slotOf(m, M4, 0);
        require(w0 == (2 | (_subWord(B + 120, 10 * L) << (2 + 61 * 2))), "claimed: only index 2 rests");
        require(BatchView.baseOf(s0, 0) == 10 * L, "index 0's base, left over");
        // index 0 rested again at its old size: its base is the same, so the settlement word is not rewritten
        _mb(M4, m, OloOps.batchW(OloOps.MODIFY, false, 0, 0, 0x1, [_o(B + 100, 10 * L), 0, 0, 0]));
        (, uint256 s1) = _slotOf(m, M4, 0);
        require(s1 == s0, "the settlement word unchanged");
        _mb(M4, m, OloOps.maskW(OloOps.CLAIM, 2, SettleFlags.WALLET, 0)); // index 1 part filled: kept
        _subIs(m, M4, 2, 1, B + 111, 3 * L, 0);
        _mb(M4, m, OloOps.maskW(OloOps.CANCEL, 2, 0, 0x1)); // some
        _subIs(m, M4, 2, 0, 0, 0, 0);
        _mb(M4, m, OloOps.maskW(OloOps.CANCEL, 0, SettleFlags.WALLET, 0xf)); // all (indices 0 and 2 the live ones)
        (w0,) = _slotOf(m, M4, 0);
        require(w0 == 2, "cancelled out: USED kept, side 0");
        _mb(M4, m, OloOps.ladderW(OloOps.POST, true, 0, SettleFlags.AUTO, B - 200, 10 * L, 2, 1)); // into a used slot, bids now
        (w0,) = _slotOf(m, M4, 0);
        require(
            w0 & 2 == 2 && BatchView.bidMask(w0) == 0x3 && BatchView.openOf(w0, 1) == 10 * L,
            "a used slot posted again, two bids"
        );
        require(
            _take(T3, m, false, 15 * L, OloOps.WALLET, OloOps.batchList(_g(M3, 1, 0x3, [B - 100, B - 101, 0, 0])))
                == 15 * L,
            "10, 5"
        );
        _mb(M3, m, OloOps.ladderW(OloOps.REPLACE, true, 1, 0, B - 150, 8 * L, 2, 1)); // settles all four
        _subIs(m, M3, 1, 2, 0, 0, 0);
        _subIs(m, M3, 1, 0, B - 150, 8 * L, 0);
        _mb(M3, m, OloOps.ladderW(OloOps.REPLACE, false, 1, SettleFlags.WALLET, B + 150, 6 * L, 1, 1)); // the side flipped
        (uint256 w1,) = _slotOf(m, M3, 1);
        require(BatchView.bidMask(w1) == 0 && BatchView.openOf(w1, 1) == 0, "an ask now, one sub-order");
        require(
            _take(T1, m, true, 6 * L, OloOps.FOK, OloOps.batchList(_g(M3, 1, 0x1, [B + 150, 0, 0, 0]))) == 6 * L, "FOK"
        );
        _mb(M2, m, OloOps.ladderW(OloOps.REPLACE, false, 5, 0, B + 300, 4 * L, 2, 1)); // a never-written slot: a post
        bytes memory past = OloOps.batchList(_g(M2, 5, 0x3, [B + 300, B + 301, 0, 0]));
        require(_rest(T2, m, true, 10 * L, B + 250, 0, 20, past) == 8 * L, "entries past the limit fill");
        require(_open(m, 20) == 2 * L, "the rest at the limit");
        // a slot of a q 1 sub-order (20 WBTC: units of 10 sat) and a q 0 one after it: 2,000,000,005 sat fill whole
        uint256[4] memory o = [_o(B + 400, 2e9), _o(B + 401, 1_234_567), 0, 0];
        _mb(M1, m, OloOps.batchW(OloOps.POST, false, 6, 0, 0, o));
        require(
            _take(T2, m, true, 2_000_000_005, 0, OloOps.batchList(_g(M1, 6, 0x3, [B + 400, B + 401, 0, 0])))
                == 2_000_000_005,
            "q 1 then q 0"
        );

        uint32 m3 = USDT_USDC;
        _place(M2, m3, true, U - 5, 50e6, 10, 0);
        _mb(M1, m3, OloOps.ladderW(OloOps.POST, true, 0, 0, U - 10, 100e6, 4, 1));
        bytes memory mixed = bytes.concat(_ids(10, U - 5), OloOps.batchList(OloOps.slotGroupAt(a[M1], 0, 0x7, U - 12)));
        require(_take(T3, m3, false, 200e6, 0, mixed) == 200e6, "a pool and a slot segment");
        _subIs(m3, M1, 0, 1, U - 11, 50e6, 50e6);
    }

    /// BIG/USDC (24 decimals at $0.001, minQuote 0): orders of q 18 and 19 beside one of q 0, a sell filling both
    /// q, a buy, a quote-mode buy, a rest of q 19 with nothing filled, and a slot of four sub-orders of mixed q.
    function _bigScenario() internal {
        uint32 m = BIG_USDC;
        _place(M1, m, false, G + 10, 1e27, 0, 0); // q 18, 1e9 units
        _place(M2, m, true, G - 10, 3e27, 1, 0); // q 19, 3e8 units
        _place(M2, m, true, G - 20, 5e8, 2, 0); // q 0, worth 5e-13 quote wei: minQuote 0 rests it
        uint256 sold = _take(T1, m, false, 1_234_567_890_123_456_789_012_345_678, 0, _ids(1, G - 10, 2, G - 20));
        require(sold == 1_234_567_890e18 + 5e8, "123,456,789 units of 1e19, then the q 0 bid whole");
        _take(T2, m, true, 4e26, 0, _ids(0, G + 10));
        _takeP(T3, m, OloOps.quoteW(true, 200, 0), _ids(0, G + 10)); // 200 quote wei: whole units of 1e18
        require(_rest(T3, m, false, 1_234_567_890_123_456_789_012_345_678, G + 30, 0, 3, "") == 0, "a rest alone");
        require(_open(m, 3) == 1_234_567_890e18, "stored with q 19");
        uint256[4] memory o = [_o(G + 40, 1e27), _o(G + 41, 3e26), _o(G + 42, 5e8), _o(G + 43, 7e25)];
        _mb(M4, m, OloOps.batchW(OloOps.POST, false, 0, 0, 0, o));
        _take(T1, m, true, 1.3e27, 0, OloOps.batchList(_g(M4, 0, 0xf, [G + 40, G + 41, G + 42, G + 43])));
        _mb(M4, m, OloOps.maskW(OloOps.CLAIM, 0, 0, 0));
    }

    /// The markets of fewer significant figures (6: WETH/USDC at 4, makers every 100th tick; 7: WBTC/USDC at 3, every
    /// 1000th; 4: WETH/USDC at 5): places, a take over an entry bound off the spacing (takers are free), a modify,
    /// takeThenRest resting at a maker tick, a stream's PLACE and MODIFY, a slot of asks, its take, a modify of every
    /// sub-order 2 spacings up (a fully filled one rested again), a take there and a cancel. Every maker tick here is
    /// on the market's spacing; one off it would revert TickOutOfRange.
    function _spacedScenario() internal {
        uint32 m = WETH_USDC_4;
        _place(M1, m, false, E + 100, 0.2e18, 0, 0);
        _place(M2, m, true, E - 200, 0.2e18, 1, 0);
        require(_take(T1, m, true, 0.05e18, 0, _ids(0, E + 150)) == 0.05e18, "an entry bound off the spacing fills");
        _modify(M1, m, 0, E + 300, 0.12e18, 0); // with fills: Claimed, Modified
        require(_rest(T2, m, false, 0.25e18, E - 300, 0, 2, _ids(1, E - 200)) == 0.2e18, "takeThenRest on 4 figures");
        require(_open(m, 2) == 0.05e18, "the rest at a maker tick");
        bytes memory ops = bytes.concat(
            OloOps.place(1, E + 500, false, 0.07e18, 3),
            OloOps.place(1, E - 500, true, 0.07e18, 4),
            OloOps.modify(1, 3, E + 600, 0.09e18)
        );
        _mc(M3, 0, bytes.concat(_hdr(cfg[WETH_USDC], cfg[m]), ops));
        require(_open(m, 3) == 0.09e18 && _open(m, 4) == 0.07e18, "a stream on 4 figures");
        uint32 m3 = WBTC_USDC_3;
        _mb(M4, m3, OloOps.ladderW(OloOps.POST, false, 0, 0, B + 1_000, 10 * L, 3, 1_000));
        bytes memory g = OloOps.batchList(_g(M4, 0, 0x7, [B + 1_000, B + 2_000, B + 3_000, 0]));
        require(_take(T3, m3, true, 15 * L, 0, g) == 15 * L, "3 figures");
        // every tick 2 spacings up, still on the spacing (index 0 fully filled: paid, rested again)
        _mb(
            M4,
            m3,
            OloOps.batchW(
                OloOps.MODIFY, false, 0, 0, 0x7, [_o(B + 3_000, 10 * L), _o(B + 4_000, 5 * L), _o(B + 5_000, 10 * L), 0]
            )
        );
        require(_take(T1, m3, true, 4 * L, 0, OloOps.batchList(_g(M4, 0, 0x1, [B + 3_000, 0, 0, 0]))) == 4 * L, "moved");
        _mb(M4, m3, OloOps.maskW(OloOps.CANCEL, 0, 0, 0x7));
        _place(M2, m3, true, B - 2_000, 3 * L, 0, 0);
        _place(M3, WETH_USDC_5, false, E + 10, 0.1e18, 5, 0);
        require(_take(T2, WETH_USDC_5, true, 0.03e18, 0, _ids(5, E + 15)) == 0.03e18, "5 figures");
    }
}
