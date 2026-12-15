// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterBase} from "./RouterBase.sol";
import {BrokerFixture} from "./broker/BrokerFixture.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OloParams} from "../src/libraries/OloParams.sol";

// The bits of a take word past every field the book's take reads and before the tag: 198-205 (`OloParams.
// TAKE_RESERVED`), and a takeThenRest's 179-205, past its rest's position. OloRouter passes a take's to the book as
// they are, its own route bits among them (FROM_PAYER, TO_RECIPIENT and FLIPS: clearing them would cost every take a
// mask, `_takeParams`), and Broker passes a take's and a takeThenRest's as its caller set them; OloFlashUncross refuses
// them (`BadLeg`, OloFlashUncrossEdgeCases). These tests pin that the core this repo builds against reads none of
// them: each runs one take with the bits clear and again, on the same state, with every one of them set, and finds
// the same outcome. A core that gave them a meaning fails here first: the router and Broker would then clear them
// before the book.
uint256 constant TAKE_UNREAD = OloParams.TAKE_RESERVED;
uint256 constant REST_UNREAD = ((1 << 27) - 1) << 179;

/// The book's own entries, and the router's, which reach the book's `takeAndPay`.
contract OloTakeReservedBitsTest is RouterBase {
    /// A route hop's bits the router leaves unread: past FROM_PAYER, TO_RECIPIENT and FLIPS (198-200).
    uint256 internal constant ROUTE_UNREAD = 0x1f << 201;

    function setUp() public {
        _setUpRouter();
    }

    /// An account-mode take of `p` by `t` over `r`: what it returns, the order it leaves and t's book balances.
    function _take(address t, Rest memory r, uint256 p) internal returns (uint256[6] memory o) {
        vm.prank(t);
        (o[0], o[1]) = book.take(OloOps.key(r.c), _l(r), OloOps.tagW(r.c, p));
        (, o[2], o[3],,) = book.orderOf(r.c, r.pos);
        o[4] = book.balanceOf(baseId, t);
        o[5] = book.balanceOf(quoteId, t);
    }

    function _sameTake(Rest memory r, uint256 p) internal {
        address t = _maker();
        uint256 snap = vm.snapshotState();
        uint256[6] memory clear = _take(t, r, p);
        vm.revertToState(snap);
        uint256[6] memory set = _take(t, r, p | TAKE_UNREAD);
        for (uint256 i; i < 6; ++i) {
            assertEq(set[i], clear[i]);
        }
        assertGt(clear[0], 0, "it filled");
    }

    /// The book's `take` reads nothing in bits 198-205: a base-mode buy, a quote-mode sell and a fill-or-kill buy.
    function test_theBooksTakeReadsNoBit198To205() public {
        _sameTake(oAsk, OloOps.takeW(true, 1e12, 0));
        _sameTake(oBid, OloOps.quoteW(false, 1e12, 0));
        _sameTake(oAsk, OloOps.fokW(true, 1e12, 0, 0));
    }

    /// A takeThenRest of `p` by `t`: what it returns, the rest it leaves and t's book balances.
    function _takeRest(address t, uint32 pos, uint256 p) internal returns (uint256[8] memory o) {
        vm.prank(t);
        (o[0], o[1], o[2], o[3]) = book.takeThenRest(OloOps.key(c), _l(oAsk), OloOps.tagW(c, p));
        (o[4], o[5],,,) = book.orderOf(c, pos);
        o[6] = book.balanceOf(baseId, t);
        o[7] = book.balanceOf(quoteId, t);
    }

    /// The book's `takeThenRest` reads nothing in bits 179-205: a buy past the ask, whose remainder rests as a bid.
    function test_theBooksTakeThenRestReadsNoBit179To205() public {
        address t = _maker();
        uint32 pos = _pos();
        uint256 p = OloOps.restW(true, 6e12, TK, 0, pos);
        uint256 snap = vm.snapshotState();
        uint256[8] memory clear = _takeRest(t, pos, p);
        vm.revertToState(snap);
        uint256[8] memory set = _takeRest(t, pos, p | REST_UNREAD);
        for (uint256 i; i < 8; ++i) {
            assertEq(set[i], clear[i]);
        }
        assertGt(clear[2], 0, "a remainder rested");
    }

    /// A `swap` reads none of its take word's router bits and passes 198-205 to the book's `takeAndPay` as they are.
    function test_aSwapPassesBits198To205Unread() public {
        Swap memory s = _sw(address(base), address(quote), 1_110_000, 1, c, _fok(false, 1_110_000, 0, 0), _l(oBid));
        uint256 snap = vm.snapshotState();
        (uint256 charged, uint256 received) = _swapAs(alice, s, 0);
        vm.revertToState(snap);
        s.take |= TAKE_UNREAD;
        (uint256 charged2, uint256 received2) = _swapAs(alice, s, 0);
        assertEq(charged2, charged);
        assertEq(received2, received);
        assertGt(received, 0);
    }

    function _twoHops(uint256 extra) internal view returns (Route memory) {
        return _rt(
            address(base),
            address(tokC),
            1_110_000,
            1,
            _hops(
                _rh(c, _fok(false, 1_110_000, 0, 0) | extra, true, false, 0, _l(oBid)),
                _rh(cN, _fok(true, 0, QM, 7_322) | extra, false, true, 0, _l(oC))
            )
        );
    }

    /// A route's hops, their own bits (198-200) aside, pass 201-205 to the book as they are.
    function test_aRoutePassesBits201To205Unread() public {
        uint256 snap = vm.snapshotState();
        (uint256 charged, uint256 received) = _routeAs(alice, _twoHops(0), 0);
        vm.revertToState(snap);
        (uint256 charged2, uint256 received2) = _routeAs(alice, _twoHops(ROUTE_UNREAD), 0);
        assertEq(charged2, charged);
        assertEq(received2, received);
        assertGt(received, 0);
    }
}

/// Broker's `take` and `takeThenRest` pass these bits to the book as their caller set them.
contract BrokerTakeReservedBitsTest is BrokerFixture {
    function setUp() public override {
        super.setUp();
        vm.startPrank(account);
        broker.depositToBook(address(quote), 1000 * LOT);
        vm.stopPrank();
    }

    /// The clone's take of `p` from `ask`: what it returns, the order it leaves and the clone's book balances.
    function _brokerTake(address ask, uint256 p) internal returns (uint256[5] memory o) {
        vm.prank(account);
        (o[0], o[1]) = broker.take(OloOps.key(c), OloOps.poolList(_poolEntry(ask)), OloOps.tagW(c, p));
        (, o[2],,,) = book.orderOf(c, posOf[ask]);
        o[3] = book.balanceOf(baseId, address(broker));
        o[4] = book.balanceOf(quoteId, address(broker));
    }

    function test_aBrokerTakePassesBits198To205Unread() public {
        address ask = _plain(T, false, 10 * LOT);
        uint256 p = OloOps.takeW(true, LOT, 0);
        uint256 snap = vm.snapshotState();
        uint256[5] memory clear = _brokerTake(ask, p);
        vm.revertToState(snap);
        uint256[5] memory set = _brokerTake(ask, p | TAKE_UNREAD);
        for (uint256 i; i < 5; ++i) {
            assertEq(set[i], clear[i]);
        }
        assertEq(clear[0], LOT, "it filled");
    }

    /// The clone's takeThenRest of `p` over `ask`: what it returns, the rest it leaves and the clone's quote balance.
    function _brokerTakeRest(address ask, uint32 pos, uint256 p) internal returns (uint256[7] memory o) {
        vm.prank(account);
        (o[0], o[1], o[2], o[3]) =
            broker.takeThenRest(OloOps.key(c), OloOps.poolList(_poolEntry(ask)), OloOps.tagW(c, p));
        (o[4], o[5],,,) = book.orderOf(c, pos);
        o[6] = book.balanceOf(quoteId, address(broker));
    }

    function test_aBrokerTakeThenRestPassesBits179To205Unread() public {
        address ask = _plain(T, false, LOT);
        uint32 pos = _pos();
        uint256 p = OloOps.restW(true, 2 * LOT, T, 0, pos);
        uint256 snap = vm.snapshotState();
        uint256[7] memory clear = _brokerTakeRest(ask, pos, p);
        vm.revertToState(snap);
        uint256[7] memory set = _brokerTakeRest(ask, pos, p | REST_UNREAD);
        for (uint256 i; i < 7; ++i) {
            assertEq(set[i], clear[i]);
        }
        assertGt(clear[2], 0, "a remainder rested");
    }
}
