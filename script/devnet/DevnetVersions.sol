// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetRouter} from "./DevnetRouter.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOloRouter} from "../../src/router/IOloRouter.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The scenario's owner side and versions: fee floors and pair settings, each fee setter's step and
/// TooManyVersions, what the book refuses (on a snapshot), the handover, maker shares at each level, versions of a
/// market by share and by fee, and what an older version allows and refuses (OLO_INDEXING 1.1).
abstract contract DevnetVersions is DevnetRouter {
    /// Fee collection (a pot with fees, an empty pot: a token no listing registered reverts UnknownToken; the
    /// listing fees, then none left), the fee recipient change, withdrawals (to the wallet, to another wallet, of 0)
    /// and a public warmPool.
    function _feesAndAdmin() internal {
        _as(D);
        book.collectFees(address(usdc));
        _as(D);
        book.collectFees(address(weth)); // an empty pot (WETH is no market's quote): logs 0
        uint256 e0 = a[D].balance;
        _as(D);
        book.collectFees(address(0)); // the native listing fees, to the fee recipient (D)
        require(address(book).balance == 0 && a[D].balance > e0, "the listing fees collected");
        _as(T1);
        book.collectFees(address(0)); // none left: FeesCollected(0, D, 0)
        _as(D);
        book.setFeeRecipient(a[ADMIN]);
        _as(T1);
        book.withdraw(address(usdc), 1e6);
        _as(T2);
        book.withdrawTo(address(usdc), 1e6, a[T3]);
        _as(T1);
        book.withdraw(address(weth), 0);
        _as(T3);
        book.warmPool(WETH_USDC, 64, 64);
    }

    /// What the book refuses, each tried as its sender on a snapshot and never sent: a withdrawal to the book or to 0
    /// (BadAddress, before UnknownToken), a fee recipient of the book or of 0 (BadAddress), a balance read of an id
    /// past the registry's 32 bits (UnknownToken; an id below them no listing registered reads 0), with `--high-ids`
    /// a new token past the registry's last id (TokenRegistryFull), and a sell whose fee is not below its quote
    /// (SellBelowFee: 1 base wei into a bid at P 1 on USDT/USDC, 50 ppm, is quote 1 and fee 1; 2 wei receive a wei).
    function _refusals() internal {
        bytes4 badAddress = IOloBookBase.BadAddress.selector;
        address usd = address(usdc);
        _refused(
            T2, abi.encodeCall(IOloBookCore.withdrawTo, (usd, 1e6, address(book))), badAddress, "withdrawTo the book"
        );
        _refused(T2, abi.encodeCall(IOloBookCore.withdrawTo, (usd, 1e6, address(0))), badAddress, "withdrawTo 0");
        _refused(T2, abi.encodeCall(IOloBookCore.withdrawTo, (address(0xDEAD), 1, address(book))), badAddress, "first");
        _refused(D, abi.encodeCall(IOloBookExt.setFeeRecipient, (address(book))), badAddress, "the book as recipient");
        _refused(D, abi.encodeCall(IOloBookExt.setFeeRecipient, (address(0))), badAddress, "0 as recipient");
        _refused(
            T1,
            abi.encodeCall(IOloBookCore.balanceOf, (usdcId | (1 << 32), a[T1])),
            IOloBookBase.UnknownToken.selector,
            "an id past the registry"
        );
        require(book.balanceOf(idBase == 0 ? 1 << 31 : 1, a[T1]) == 0, "devnet: an id no listing registered reads 0");
        if (idBase != 0) {
            require(book.tokenCount() == type(uint32).max, "devnet: --high-ids, the registry's last id taken");
            // the extension, a contract no listing registered
            _refusedV(
                T3,
                LISTING_FEE,
                abi.encodeCall(IOloBookExt.listMarketQuote, (ext, address(usdc), 300, 6, 1e6, 0)),
                IOloBookBase.TokenRegistryFull.selector,
                "a token past the registry's last id"
            );
        }
        uint256 snap = vm.snapshotState();
        MarketWord c = cfg[USDT_USDC];
        vm.prank(a[M1]);
        book.place(OloOps.key(c), OloOps.placeW(true, U, 1_000, 900, 0));
        bytes memory list = _ids(900, U);
        bytes memory one = _takeData(c, list, OloOps.takeW(false, 1, 0));
        _refused(T1, one, IOloBookBase.SellBelowFee.selector, "a sell receiving nothing");
        vm.prank(a[T1]);
        (uint256 sold, uint256 received) = book.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(false, 2, 0)));
        require(sold == 2 && received == 1, "devnet: 2 wei sold receive a wei");
        vm.revertToState(snap);
    }

    /// The book's handover: a proposal, withdrawn, another, accepted, and the new owner's first changes (WETH/USDC's
    /// share, its version 3; the global share); then a fee collection to the new recipient.
    function _handover() internal {
        _as(D);
        book.transferOwnership(a[T3]);
        _as(D);
        book.transferOwnership(address(0)); // withdrawn
        _as(D);
        book.transferOwnership(a[OWNER]);
        _as(OWNER);
        book.acceptOwnership();
        _setShare(OWNER, WETH_USDC, 6_500);
        _as(OWNER);
        book.setGlobalMakerShare(8_000);
        _as(ADMIN);
        book.collectFees(address(usdc));
    }

    /// The owner's listing defaults (by the new owner): the global fee floor, from the 50 the book was born with to
    /// 100, and what a listing below it, or below its pair's own floor, meets (FeeTooLow, before a token's code and
    /// before base == quote); a pair's floor under the global one, named quote first, lists WBTC/USDT at it (market 8,
    /// at the global share); a pair's floor of 0 and a pair's share list WETH/USDT at 0 ppm (market 9, at its pair's
    /// share); a lifted pair floor, and 0 is FeeTooLow again; each fee setter's step of at most 10,000 ppm and the
    /// last version (`_stepScenario`); the setters' own refusals (a market's own share and fee NoChange); then every
    /// pair setting lifted and the global floor back to 0, so the devnet leaves no floor in force (the harnesses list
    /// after it).
    function _levelsScenario() internal {
        bytes4 tooLow = IOloBookBase.FeeTooLow.selector;
        bytes4 bad = IOloBookBase.BadMarketConfig.selector;
        bytes4 tooHigh = IOloBookBase.MakerShareTooHigh.selector;
        address w = address(weth);
        address t = address(usdt);
        address b = address(wbtc);
        _as(OWNER);
        book.setGlobalFeeFloor(100); // a step of 50 from the birth floor
        _refusedV(T3, LISTING_FEE, _listing(b, t, 99, 6), tooLow, "a fee below the global floor");
        _refusedV(T3, LISTING_FEE, _listing(b, b, 99, 6), tooLow, "the floor before base == quote");
        _refusedV(T3, LISTING_FEE, _listing(address(0xC0DE), t, 99, 6), tooLow, "the floor before a token's code");
        _refusedV(T3, LISTING_FEE, _listing(b, b, 100, 6), bad, "base == quote at the floor");
        _as(OWNER);
        book.setPairFeeFloor(t, b, 30, true); // under the global floor, named quote first
        _refusedV(T3, LISTING_FEE, _listing(b, t, 29, 6), tooLow, "a fee below its pair's floor");
        _as(T3);
        book.listMarketQuote{value: LISTING_FEE}(b, t, 30, 6, 1e6, 16);
        _as(OWNER);
        book.setPairFeeFloor(w, t, 0, true);
        _as(OWNER);
        book.setPairMakerShare(t, w, 3_000, true);
        _as(T3);
        book.listMarketQuote{value: LISTING_FEE}(w, t, 0, 6, 1e6, 16);
        _as(OWNER);
        book.setPairFeeFloor(t, w, 0, false); // lifted: the global floor again
        _refusedV(T3, LISTING_FEE, _listing(w, t, 0, 5), tooLow, "a lifted pair floor");
        _cfgs();
        require(nMarkets == WETH_USDT, "devnet: markets 8 and 9");
        require(
            cfg[WBTC_USDT].makerBps() == 8_000 && cfg[WETH_USDT].makerBps() == 3_000,
            "devnet: 8 at the global share, 9 at its pair's (MarketListed's C)"
        );
        _stepScenario();
        // the setters' refusals
        bytes memory data = abi.encodeCall(IOloBookExt.setGlobalMakerShare, (10_001));
        _refused(OWNER, data, tooHigh, "a global share above 10,000");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setPairMakerShare, (b, b, 0, true)), bad, "a pair of one token");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setPairMakerShare, (b, t, 10_001, false)), tooHigh, "a lift's bps");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setPairMakerShare, (b, t, 5, false)), bad, "a lift names no share");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setPairFeeFloor, (b, t, 5, false)), bad, "a lift names no floor");
        _refused(
            OWNER,
            abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (1_000_001)),
            bad,
            "a floor above 1,000,000, before the step"
        );
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketMakerShare, (0, 1)), _unknown(), "market 0");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketMakerShare, (1 << 32, 1)), _unknown(), "an id of 2^32");
        _refused(
            OWNER,
            abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 1_000_001, 0)),
            bad,
            "a fee above 1,000,000, first"
        );
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (nMarkets + 1, 1, 0)), _unknown(), "a market never");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 300, 0)), _noChange(), "its own fee");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketMakerShare, (WETH_USDC, 6_500)), _noChange(), "its share");
        _refused(
            D, abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (10_101)), _notOwner(), "not the owner, before the step"
        );
        // orders on the two new markets
        _place(M1, WBTC_USDT, false, B + 100, 3 * L, 0, 0);
        _place(M2, WBTC_USDT, true, B - 100, 3 * L, 1, 0);
        _place(M1, WETH_USDT, false, E + 100, 0.5e18, 0, 0);
        _place(M2, WETH_USDT, true, E - 100, 0.5e18, 1, 0);
        _take(T1, WBTC_USDT, true, L, 0, _ids(0, B + 100));
        _take(T2, WETH_USDT, false, 0.1e18, 0, _ids(1, E - 100)); // 0 ppm: no fee
        _claim(M1, WBTC_USDT, 0, 0);
        _claim(M2, WETH_USDT, 1, 0);
        // none left in force
        _as(OWNER);
        book.setPairMakerShare(w, t, 0, false);
        _as(OWNER);
        book.setPairMakerShare(address(usdc), b, 0, false); // market 7's pair share
        _as(OWNER);
        book.setPairFeeFloor(b, t, 0, false); // from 10,100 to the global 100: a step of exactly 10,000
        _as(OWNER);
        book.setGlobalFeeFloor(0);
    }

    /// Each owner call moves a fee or a floor by at most 10,000 ppm, up or down (FeeStepTooLarge, each setter's last
    /// check: NotOwner and its BadMarketConfig cases come first whatever the step), with the global floor at 100:
    /// setGlobalFeeFloor 10,101 refused (10,100 allowed); a first pair floor 10,001 from the global one refused
    /// (WETH/WBTC, which has none; 10,000 allowed); WBTC/USDT's floor, 30 (market 8 listed at it), moved 10,001 up
    /// refused, 10,000 up sent (10,030), then to 10,101, whose lift to the global 100 is 10,001 (refused) until it
    /// steps back to 10,100 (lifted at the end); setMarketFee on WETH/USDC 300 -> 10,301 refused (10,300 allowed).
    /// Then the last version (TooManyVersions, OLO_INDEXING 1.1), with WETH/USDC's registry word (slot 10 + id) stored
    /// at version 65,534: a fee change makes 65,535; stored at 65,535, a fee or share change is refused, after
    /// NoChange and FeeStepTooLarge. Refusals and allowed calls tried on a snapshot, the floor moves sent.
    function _stepScenario() internal {
        bytes4 step = IOloBookBase.FeeStepTooLarge.selector;
        bytes4 bad = IOloBookBase.BadMarketConfig.selector;
        address w = address(weth);
        address t = address(usdt);
        address b = address(wbtc);
        // setGlobalFeeFloor: NotOwner, BadMarketConfig (above 500,000), FeeStepTooLarge
        _refused(OWNER, abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (10_101)), step, "the global floor 10,001 up");
        _allowed(OWNER, abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (10_100)), "the global floor 10,000 up");
        // setPairFeeFloor: NotOwner, BadMarketConfig (above 500,000, or one token; a lift naming a value), the step
        bytes memory far = abi.encodeCall(IOloBookExt.setPairFeeFloor, (w, b, 10_101, true));
        _refused(D, far, _notOwner(), "a pair floor: not the owner, first");
        _refused(
            OWNER, abi.encodeCall(IOloBookExt.setPairFeeFloor, (w, w, 10_101, true)), bad, "one token, before the step"
        );
        _refused(
            OWNER,
            abi.encodeCall(IOloBookExt.setPairFeeFloor, (w, b, 1_000_001, true)),
            bad,
            "1,000,001, before the step"
        );
        _refused(
            OWNER,
            abi.encodeCall(IOloBookExt.setPairFeeFloor, (w, b, 10_101, false)),
            bad,
            "a lift naming a floor, first"
        );
        _refused(OWNER, far, step, "a first pair floor 10,001 from the global one");
        _allowed(OWNER, abi.encodeCall(IOloBookExt.setPairFeeFloor, (w, b, 10_100, true)), "a first one 10,000 from it");
        _refused(
            OWNER, abi.encodeCall(IOloBookExt.setPairFeeFloor, (b, t, 10_031, true)), step, "a pair floor 10,001 up"
        );
        _as(OWNER);
        book.setPairFeeFloor(b, t, 10_030, true); // 10,000 up
        _as(OWNER);
        book.setPairFeeFloor(t, b, 10_101, true);
        bytes memory lift = abi.encodeCall(IOloBookExt.setPairFeeFloor, (b, t, 0, false));
        _refused(OWNER, lift, step, "a lift 10,001 down to the global floor");
        _as(OWNER);
        book.setPairFeeFloor(b, t, 10_100, true); // a step back: its lift is 10,000
        _allowed(OWNER, lift, "a lift 10,000 down");
        // setMarketFee: NotOwner, BadMarketConfig, UnknownMarket, NoChange, FeeStepTooLarge, TooManyVersions
        bytes memory fee = abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 10_301, 0));
        _refused(D, fee, _notOwner(), "a fee change: not the owner, first");
        _refused(OWNER, fee, step, "a fee change 10,001 up");
        _allowed(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 10_300, 0)), "a fee change 10,000 up");
        (uint24 floor,, bool set,,,) = book.pairDefaultsOf(b, t);
        require(set && floor == 10_100, "devnet: WBTC/USDT's floor 10,100");
        _lastVersion(fee);
    }

    /// WETH/USDC's last version, on a snapshot: its registry word stored at version 65,534, then 65,535 (`fee` a step
    /// past 10,000 from its fee).
    function _lastVersion(bytes memory fee) internal {
        bytes4 last = IOloBookBase.TooManyVersions.selector;
        uint256 c = MarketWord.unwrap(cfg[WETH_USDC]);
        uint256 snap = vm.snapshotState();
        vm.store(address(book), bytes32(REGISTRY + WETH_USDC), bytes32(_atVersion(c, 65_534)));
        _allowed(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 400, 0)), "version 65,534 to 65,535");
        vm.store(address(book), bytes32(REGISTRY + WETH_USDC), bytes32(_atVersion(c, 65_535)));
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 400, 0)), last, "a fee past 65,535");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketMakerShare, (WETH_USDC, 6_000)), last, "a share past it");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDC, 300, 0)), _noChange(), "NoChange first");
        _refused(OWNER, fee, IOloBookBase.FeeStepTooLarge.selector, "the step before TooManyVersions");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setMarketMakerShare, (WETH_USDC, 6_500)), _noChange(), "its share");
        vm.revertToState(snap);
    }

    /// Versions of WBTC/USDC (market 2, 500 ppm, at version 2 since `_setShares`), by the owner (OLO_INDEXING 1.1):
    /// orders rest in the current version; a fee change to 600 makes the next version in place (MarketConfigSet: the
    /// same id and key K, no listing, no value taken; its first 600 positions warmed, no 512 bound), and the orders
    /// rest on in the version before, which `_olderMatrix` takes, settles and refuses; a taker then lists the
    /// parameters at 600 (market 10, a market of its own, paying the listing fee) while 500, market 2's listing,
    /// stays taken (MarketExists); the fee set back to 500 is the next version again, never version 2; an order of
    /// the version before it fills in a take of its own.
    function _versionsScenario() internal {
        uint32 m = WBTC_USDC;
        MarketWord c0 = cfg[m];
        _place(M2, m, false, B + 700, 5 * L, 300, 0);
        _place(M2, m, true, B - 700, 5 * L, 301, 0);
        _place(M1, m, false, B + 720, 5 * L, 302, 0);
        _place(M2, m, true, B - 720, 5 * L, 303, 0);
        _place(M4, m, true, B - 730, 5 * L, 304, 0);
        _place(M3, m, false, B + 730, 2 * L, 305, 0);
        _mb(M3, m, OloOps.ladderW(OloOps.POST, false, 300, 0, B + 710, 4 * L, 3, 1)); // asks B+710 .. B+712
        _mb(M4, m, OloOps.ladderW(OloOps.POST, true, 301, 0, B - 710, 3 * L, 2, 1)); // bids B-710, B-711
        _take(T1, m, true, 2 * L, 0, _ids(302, B + 720)); // part filled
        uint256 held = address(book).balance;
        uint32 count = nMarkets;
        _setFee(OWNER, m, 600, 600);
        MarketWord c1 = cfg[m];
        require(
            book.marketCount() == count && address(book).balance == held && _k(c1) == _k(c0),
            "devnet: a fee change lists no market, takes no value and keeps the key"
        );
        require(book.orderWord(c1, 599) == 1 << 94 && book.orderWord(c1, 600) == 0, "devnet: 600 positions warmed");
        (uint16 bps, bool listed, bool current) = book.makerShareOf(c0);
        require(bps == 0 && listed && !current, "devnet: makerShareOf the version before: (0, true, false)");
        (bps, listed, current) = book.makerShareOf(OloOps.key(c1));
        require(bps == c1.makerBps() && listed && current, "devnet: makerShareOf K: the current version's share");
        _olderMatrix(m, c0);
        // the fee market 2 moved to is free: a taker's listing there is a market of its own; 500's stays taken
        _refusedV(T3, LISTING_FEE, _listing(address(wbtc), address(usdc), 500, 6), _exists(), "market 2's listing");
        held = address(book).balance;
        _as(T3);
        book.listMarketQuote{value: LISTING_FEE}(address(wbtc), address(usdc), 600, 6, 1e6, 16);
        _cfgs();
        MarketWord c10 = cfg[WBTC_USDC_600];
        require(
            nMarkets == WBTC_USDC_600 && address(book).balance == held + LISTING_FEE && c10.feePpm() == 600
                && _k(c10) != _k(c1),
            "devnet: market 10, WBTC/USDC at 600 ppm, a listing of its own, paying the listing fee"
        );
        _place(M2, WBTC_USDC_600, false, B + 800, 3 * L, 0, 0);
        _place(M2, WBTC_USDC_600, true, B - 800, 3 * L, 1, 0);
        _take(T2, WBTC_USDC_600, true, L, 0, _ids(0, B + 800));
        // the fee set back: 600 -> 500, the next version (500 ppm again, a version number of its own)
        _setFee(OWNER, m, 500, 8);
        require(cfg[m].feePpm() == c0.feePpm() && cfg[m].version() == c1.version() + 1, "devnet: a fee set back");
        _takeV(T3, c1, true, L, 0, _ids(302, B + 740)); // the order of the version before, at its 600 ppm
        _place(M2, m, false, B + 760, 2 * L, 306, 0);
    }

    /// What an older version allows and refuses (OLO_INDEXING 1.1), `c0` market `m`'s version before its current one:
    /// refused, each tried on a snapshot, in the book's order: a place, a rest or a post naming its market by a C,
    /// older or current (only K rests an order: UnknownMarket, after the tick and the size), a modify, a modify
    /// keeping its order, a batch replace and a batch modify of a live slot naming the older version (MarketFrozen;
    /// a modify naming no version too, one of an empty position before NoOrder; a batch modify of an empty slot
    /// NoOrder first), a stream's PLACE or MODIFY under its C (MarketFrozen, a CANCEL before it reverted with it), a
    /// CANCEL of its order under K (K names the current version: NoOrder), and a tag no version has (a cancel
    /// NoOrder, a fill-or-kill take FokNotFilled); then what it allows, sent: takes of its pool orders and sub-orders
    /// at its own fee, a router hop naming its C, takeThenRest under its C filling all (nothing rests) and under K with
    /// its tag (the fills there, the rest in the current version), cancel and claim by its tag, batch claim and
    /// cancel, a stream's CLAIM and CANCEL under its C, the move of 3.2 (one stream: a CANCEL under its C and the
    /// PLACE under K), a position number and a slot number live in it taken again in the current version (two orders,
    /// two slots), and warmPool (the current version's positions).
    function _olderMatrix(uint32 m, MarketWord c0) internal {
        MarketWord c1 = cfg[m];
        MarketWord k = OloOps.key(c1);
        bytes4 notCurrent = IOloBookBase.MarketFrozen.selector;
        bytes4 noOrder = IOloBookBase.NoOrder.selector;
        // a place names its market by K: a C, older or current, is no market's key
        uint256 p = OloOps.placeW(false, B + 730, L, 310, 0);
        _refused(M1, abi.encodeCall(IOloBookCore.place, (c0, p)), _unknown(), "place under an older C");
        _refused(M1, abi.encodeCall(IOloBookCore.place, (c1, p)), _unknown(), "place under the current C");
        p = OloOps.placeW(false, 3_000_000, L, 310, 0);
        _refused(
            M1, abi.encodeCall(IOloBookCore.place, (c0, p)), IOloBookBase.TickOutOfRange.selector, "the tick first"
        );
        p = OloOps.placeW(false, B + 730, 1, 310, 0);
        _refused(
            M1, abi.encodeCall(IOloBookCore.place, (c0, p)), IOloBookBase.SizeOutOfRange.selector, "the size first"
        );
        p = OloOps.placeW(false, B + 730, L, 310, 0x01);
        _refused(M1, abi.encodeCall(IOloBookCore.place, (c0, p)), _unknown(), "the market before the flags");
        // in place: in the current version only
        _refused(M1, _modifyData(c0, OloOps.modifyW(302, B + 740, L, 0)), notCurrent, "modify");
        p = OloOps.modifyW(302, B + 740, L, 0x01);
        _refused(M1, _modifyData(c0, p), IOloBookBase.BadFlags.selector, "modify: the flags first");
        // 302: 2 of 5 filled, 3 open at B + 720: a modify keeping it would pay its fills
        _refused(M1, _modifyData(c0, OloOps.modifyW(302, B + 720, 3 * L, 0)), notCurrent, "a modify keeping its order");
        p = OloOps.modifyW(302, B + 740, L, 0);
        _refused(M1, abi.encodeCall(IOloBookCore.modify, (k, p)), notCurrent, "a modify naming no version");
        _refused(
            M1, _modifyData(c0, OloOps.modifyW(310, B + 740, L, 0)), notCurrent, "an empty position, before NoOrder"
        );
        // takeThenRest's rest goes to the current version, by K only
        p = OloOps.restW(true, 2 * L, B - 650, 0, 311);
        _refused(T1, abi.encodeCall(IOloBookCore.takeThenRest, (c0, "", p)), _unknown(), "a rest under an older C");
        _refused(T1, abi.encodeCall(IOloBookCore.takeThenRest, (c1, "", p)), _unknown(), "a rest under the current C");
        // batch: a post names its market by K; a replace and a modify name the version, which must be current
        bytes4 sel = IOloBookCore.manageBatchSubs.selector;
        uint256[3] memory w = OloOps.ladderW(OloOps.POST, false, 302, 0, B + 730, L, 2, 1);
        _refused(M3, abi.encodeWithSelector(sel, c0, w[0], OloOps.wordsOf(w)), _unknown(), "a post under an older C");
        w = OloOps.ladderW(OloOps.REPLACE, false, 300, 0, B + 730, L, 2, 1);
        _refused(M3, OloOps.batchCalldata(sel, c0, w), notCurrent, "batch replace");
        w = OloOps.batchW(OloOps.MODIFY, false, 300, 0, 0x2, [uint256(0), _o(B + 731, L), 0, 0]);
        _refused(M3, OloOps.batchCalldata(sel, c0, w), notCurrent, "batch modify of a live slot");
        w = OloOps.batchW(OloOps.MODIFY, false, 302, 0, 0x2, [uint256(0), _o(B + 731, L), 0, 0]);
        _refused(M3, OloOps.batchCalldata(sel, c0, w), noOrder, "batch modify of an empty slot: NoOrder first");
        // a stream: under the older C its PLACE or MODIFY; under K a CANCEL reaches the current version only
        bytes memory hdr = _hdr(c0, cfg[WETH_USDC]);
        bytes memory placeOp = OloOps.place(0, B + 730, false, L, 310);
        _refused(M2, _mcData(0, bytes.concat(hdr, placeOp)), notCurrent, "multicall PLACE");
        _refused(
            M2, _mcData(0, bytes.concat(hdr, OloOps.cancel(0, 303), placeOp)), notCurrent, "its CANCEL reverted too"
        );
        _refused(M2, _mcData(0, bytes.concat(hdr, OloOps.modify(0, 303, B - 730, L))), notCurrent, "multicall MODIFY");
        bytes memory underK = bytes.concat(_hdr(k, cfg[WETH_USDC]), OloOps.cancel(0, 303));
        _refused(M2, _mcData(0, underK), noOrder, "a CANCEL under K of an older version's order");
        // a tag no version has (c0's fee one ppm off): fills nothing, settles nothing
        MarketWord none = MarketWord.wrap(MarketWord.unwrap(c0) ^ (uint256(1) << 188));
        p = OloOps.fokW(true, L, 0, 0);
        _refused(T1, _takeData(none, _ids(300, B + 700), p), IOloBookBase.FokNotFilled.selector, "a tag no version has");
        _refused(M2, _cancelData(none, OloOps.posW(300, 0)), noOrder, "a cancel under a tag no version has");
        // allowed
        _takeV(T1, c0, true, L, 0, _ids(300, B + 700)); // at its own fee, 500 ppm
        _takeV(T2, c0, true, 5 * L, 0, OloOps.batchList(_g(M3, 300, 0x3, [B + 710, B + 711, 0, 0]))); // 4, then 1
        _takeV(T3, c0, false, L, 0, _ids(301, B - 700));
        if (router != address(0)) _routerOld(c0);
        // takeThenRest under the older C: allowed while nothing is left to rest
        bytes memory last = OloOps.batchList(_g(M3, 300, 0x2, [0, B + 711, 0, 0]));
        (uint256 filled,) = _restW(T1, c0, OloOps.restW(true, L, B + 711, 0, 312), last);
        require(filled == L, "devnet: takeThenRest under an older C filling all");
        // under K: its fills in the older version (its tag), its rest in the current one
        (uint256 got, uint256 orderId) =
            _restW(T2, k, OloOps.tagW(c0, OloOps.restW(false, 7 * L, B - 730, 0, 314)), _ids(304, B - 730));
        require(got == 5 * L && orderId == OloOps.tagW(c1, 314), "devnet: takeThenRest across versions");
        require(_openV(c1, 314) == 2 * L, "devnet: its rest in the current version");
        _cancelV(M2, c0, 300, 0); // with fills: Claimed, Cancelled
        _claimV(M1, c0, 302, 0); // part filled: 3 left open
        _mbV(M3, c0, OloOps.maskW(OloOps.CLAIM, 300, 0, 0));
        _mbV(M3, c0, OloOps.maskW(OloOps.CANCEL, 300, 0, 0x4));
        _mc(M2, 0, bytes.concat(hdr, OloOps.claim(0, 301), OloOps.cancel(0, 303)));
        // the move: one stream, the order cancelled in the older version and placed again under K
        _mc(M3, 0, bytes.concat(_hdr(c0, k), OloOps.cancel(0, 305), OloOps.place(1, B + 730, false, 2 * L, 305)));
        require(_openV(c0, 305) == 0 && _openV(c1, 305) == 2 * L, "devnet: moved to the current version");
        // a position number and a slot number live in the older version, taken again in the current one
        _place(M1, m, false, B + 740, 2 * L, 302, 0);
        require(_openV(c0, 302) == 3 * L && _openV(c1, 302) == 2 * L, "devnet: two live orders on position 302");
        _takeV(T1, c0, true, L, 0, _ids(302, B + 720)); // one take a version
        _take(T2, m, true, L / 2, 0, _ids(302, B + 740));
        _mb(M4, m, OloOps.ladderW(OloOps.POST, true, 301, 0, B - 740, 2 * L, 2, 1));
        _mbV(M4, c0, OloOps.maskW(OloOps.CANCEL, 301, 0, 0x3));
        _as(T3);
        book.warmPool(m, 600, 8); // the current version's positions 600 .. 607
        require(book.orderWord(c1, 607) == 1 << 94 && book.orderWord(c0, 607) == 0, "devnet: warmPool, the current");
    }

    /// A router swap over an older version (its hop names that version's C, OLO_ROUTER.md): T3 sells 2,000,000 WBTC
    /// sat exact in into the bid at position 301 there.
    function _routerOld(MarketWord c0) internal {
        bytes memory bid = _ids(301, B - 700);
        uint256 amt = 2 * L;
        (, uint256 out) = _sim(c0, OloOps.fokW(false, amt, 0, 0), bid);
        Plan memory p = _plan(
            a[T3],
            address(wbtc),
            address(usdc),
            amt,
            out,
            _legs1(MarketWord.unwrap(c0), OloOps.fokW(false, amt, 0, 0), bid)
        );
        _swap(T3, 0, p, amt, out, new Kept[](0), "an older version");
    }
}
