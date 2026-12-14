// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterBase} from "./RouterBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {MockPermitERC20} from "../script/olo/MockPermitERC20.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;
import {console2} from "forge-std/console2.sol";
import {OloBook} from "olobook/src/OloBook.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";

/// A minimal contract wallet that has approved the book: two takes of one route in one transaction, the second sized by
/// the first's output and paying its own output straight to `to` (`takeAndPay`), as the router does. No signature or
/// owner check: a real smart wallet adds its own.
contract TwoTakeWallet {
    function twoTakes(
        IOloBook book,
        MarketWord k0,
        bytes calldata l0,
        uint256 p0,
        MarketWord k1,
        bytes calldata l1,
        uint256 p1,
        address to
    ) external {
        (, uint256 got) = book.take(k0, l0, p0);
        // the second take spends what the first returned: its amount field, bits 1-112
        book.takeAndPay(k1, l1, p1 | got << 1, to);
    }
}

/// Gas of OloRouter against direct wallet-mode takes of the same fills (run with --isolate). Each row logs frame gas
/// and, as `rc_`, receipt gas (the frame less the refund it earns, capped at a fifth: what the sender pays). Only a
/// native ETH swap earns one among the swaps: the router's WETH balance goes zero -> nonzero -> zero inside it.
/// Warm state: past swaps left the recipient holding B, Q and C and the router's book account of Q a two-hop's kept
/// dust (its only written account: a one-take swap leaves the router nothing), the direct taker took once, alice and
/// the direct taker approved for good, and the recipient holds ETH. GasBenchRouterFirst runs the same rows on a fresh
/// router and recipient. N orders of 2e12 B (q 4)
/// one tick apart from TK (asks) or TB (bids) on market M, a maker each; the batch rows the same as slots of four
/// asks, each group named in full. The book and the router are the hirun artifacts, as they ship. `wallet_two_hops` is
/// the two-hop row's two direct takes sent in one transaction by a contract wallet (TwoTakeWallet), the second baseline
/// a route is held against.
contract GasBenchRouter is RouterBase {
    address direct = address(0xD1EC7);

    uint256 constant ORDER = 2e12;
    uint8 constant W = OloOps.WALLET;

    /// A bench row's swap in one shape for every row, named by its tokens and amounts, converted to `swap` (one leg) or
    /// `swapRoute` (`_swapOf`, `_routeOf`). `dust` is the keep of a leg whose output is not tokenOut; the rest of it,
    /// `exactOut` and `refundTo` are not read (the router keeps nothing of tokenIn or tokenOut).
    struct Dust {
        address token;
        uint256 amount;
    }

    struct Leg {
        uint256 c; // the C of the version whose orders the list names
        uint256 params; // the take's params word (no tag)
        bytes list;
    }

    struct Plan {
        address tokenIn;
        address tokenOut;
        bool exactOut;
        uint256 amountIn;
        uint256 amountOut;
        Dust[] dust;
        address recipient;
        address refundTo;
        uint256 deadline;
        bool unwrapOut;
        Leg[] hops;
    }

    function _sp(
        address tokenIn,
        address tokenOut,
        bool exactOut,
        uint256 amountIn,
        uint256 amountOut,
        Dust[] memory dust,
        Leg[] memory hops
    ) internal view returns (Plan memory) {
        return Plan(
            tokenIn, tokenOut, exactOut, amountIn, amountOut, dust, rcpt, address(0), block.timestamp, false, hops
        );
    }

    function _hop(MarketWord cc, uint256 params, bytes memory list) internal pure returns (Leg memory) {
        return Leg(MarketWord.unwrap(cc), params, list);
    }

    function _one(Leg memory h) internal pure returns (Leg[] memory hops) {
        hops = new Leg[](1);
        hops[0] = h;
    }

    function _two(Leg memory h0, Leg memory h1) internal pure returns (Leg[] memory hops) {
        hops = new Leg[](2);
        (hops[0], hops[1]) = (h0, h1);
    }

    function _none() internal pure returns (Dust[] memory) {}

    function _d(address t, uint256 a) internal pure returns (Dust[] memory d) {
        d = new Dust[](1);
        d[0] = Dust(t, a);
    }

    function _d(address t0, uint256 a0, address t1, uint256 a1) internal pure returns (Dust[] memory d) {
        d = new Dust[](2);
        (d[0], d[1]) = (Dust(t0, a0), Dust(t1, a1));
    }

    function setUp() public virtual {
        _accounts();
        _warm();
    }

    /// The router, the book and its markets (RouterBase), the direct taker funded and approved, the recipient an account.
    function _accounts() internal {
        _setUpRouter();
        _give(direct, address(base), 1e24);
        _give(direct, address(quote), 1e24);
        _give(direct, address(tokC), 1e24);
        _give(direct, address(weth), 1e21);
        _approve(direct, address(base), address(book));
        _approve(direct, address(quote), address(book));
        _approve(direct, address(tokC), address(book));
        _approve(direct, address(weth), address(book));
        vm.deal(rcpt, 1); // an account already (an ETH payment to a new one costs 25,000 more)
    }

    /// Warm: the recipient's first B, Q and C, the router's Q account written (a two-hop's kept dust); one direct take.
    function _warm() internal {
        vm.startPrank(alice);
        _go(
            _sp(
                address(base),
                address(quote),
                false,
                1_111_000,
                0,
                _d(address(base), 1_000),
                _one(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)))
            )
        );
        _go(
            _sp(
                address(quote),
                address(base),
                false,
                1_111_000,
                0,
                _d(address(quote), 8_479),
                _one(_hop(c, _fok(true, 1_102_521, QM, 0), _l(oAsk)))
            )
        );
        _go(
            _sp(
                address(quote),
                address(tokC),
                true,
                2e6,
                999_999,
                _d(address(tokC), 1),
                _one(_hop(cN, _fok(true, 1_000_000, 0, 1), _l(oC)))
            )
        );
        _goV(
            _sp(
                address(weth),
                address(quote),
                false,
                1_234_567_890_123_456_789,
                0,
                _d(address(weth), 123_456_789),
                _one(_hop(cW, _fok(false, 1_234_567_890_000_000_000, 0, 0), _l(oWB)))
            ),
            1_234_567_890_123_456_789
        );
        // a two-hop swap leaves the router's Q account written (an intermediate's kept dust), as a running router's
        _go(
            _sp(
                address(base),
                address(tokC),
                false,
                1_111_000,
                0,
                _d(address(base), 1_000, address(quote), 7_322),
                _two(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)), _hop(cN, _fok(true, 0, QM, 7_322), _l(oC)))
            )
        );
        vm.stopPrank();
        vm.prank(direct);
        book.take(OloOps.key(c), _l(oAsk), OloOps.tagW(c, OloOps.takeW(true, 1e6, W)));
    }

    function _log(string memory k) internal view {
        string memory row = _row(k);
        console2.log(string.concat("GAS ", row), _gas());
        console2.log(string.concat("GAS rc_", row), _receipt());
    }

    /// A row's name: `k`; `first_k` on a fresh router (GasBenchRouterFirst).
    function _row(string memory k) internal pure virtual returns (string memory) {
        return k;
    }

    /// `n` orders of `amt` on M from TK up (asks) or TB down (bids); their pool list.
    function _ladder(bool isBid, uint256 n, uint256 amt) internal returns (bytes memory e) {
        for (uint256 i; i < n; ++i) {
            e = bytes.concat(e, _e(_rest(c, isBid, isBid ? TB - i : TK + i, amt)));
        }
        e = OloOps.poolList(e);
    }

    /// `slots` batch slots of four asks of 2e12 each from TK up, a maker each; their batch list (each group in full).
    function _slots(uint256 slots) internal returns (bytes memory g) {
        for (uint256 k; k < slots; ++k) {
            address mk = _restMaker();
            uint256 t = TK + 4 * k;
            _give(mk, address(base), 4 * ORDER);
            _approve(mk, address(base), address(book));
            vm.prank(mk);
            _mb(c, OloOps.ladderW(OloOps.POST, false, 0, 0x02, t, ORDER, 4, 1));
            g = bytes.concat(g, OloOps.slotGroup(mk, 0, 0xf, [t, t + 1, t + 2, t + 3]));
        }
        g = OloOps.batchList(g);
    }

    /// The direct wallet take over the orders of the version `cc` names (logged as `direct_<tag>`); returns its
    /// amounts.
    function _direct(string memory tag, MarketWord cc, uint256 params, bytes memory list)
        internal
        returns (uint256 b, uint256 q)
    {
        vm.prank(direct);
        (b, q) = book.take(OloOps.key(cc), list, OloOps.tagW(cc, params));
        if (bytes(tag).length != 0) _log(string.concat("direct_", tag));
    }

    /// The router's swap from alice (logged as `router_<tag>`).
    function _route(string memory tag, Plan memory p, uint256 value) internal {
        Route memory r = _routeOf(p);
        bytes memory data = p.hops.length == 1 ? _swapData(_swapOf(p)) : _routeData(r);
        uint256 s1 = vm.snapshotState();
        vm.prank(alice);
        _send(router, data, value);
        _log(string.concat("router_", tag));
        // the same single take through swapRoute (logged as `route1_<tag>`)
        if (p.hops.length == 1) {
            vm.revertToState(s1);
            data = _routeData(r);
            vm.prank(alice);
            _send(router, data, value);
            _log(string.concat("route1_", tag));
        }
    }

    /// A swap through the router's entries, from a row's plan (inside a startPrank).
    function _go(Plan memory p) internal {
        _goV(p, 0);
    }

    function _goV(Plan memory p, uint256 value) internal {
        _send(router, p.hops.length == 1 ? _swapData(_swapOf(p)) : _routeData(_routeOf(p)), value);
    }

    function _swapOf(Plan memory p) internal pure returns (Swap memory) {
        Leg memory h = p.hops[0];
        return Swap(
            p.tokenIn, p.tokenOut, p.amountIn, p.amountOut, p.recipient, p.deadline, p.unwrapOut, h.c, h.params, h.list
        );
    }

    /// The route of `p.hops`: a hop whose input is tokenIn pays from the payer, one whose output is tokenOut delivers to
    /// the recipient, and the dust `p` signs for another output is that hop's keep.
    function _routeOf(Plan memory p) internal view returns (Route memory r) {
        r = Route(
            p.tokenIn,
            p.tokenOut,
            p.amountIn,
            p.amountOut,
            p.recipient,
            p.deadline,
            p.unwrapOut,
            new RouteHop[](p.hops.length)
        );
        for (uint256 i; i < p.hops.length; ++i) {
            Leg memory h = p.hops[i];
            MarketWord cc = MarketWord.wrap(h.c);
            bool buy = h.params & 1 != 0;
            address inTok = book.tokenAddr(buy ? cc.quoteId() : cc.baseId());
            address outTok = book.tokenAddr(buy ? cc.baseId() : cc.quoteId());
            uint256 keep;
            if (outTok != p.tokenOut) {
                for (uint256 j; j < p.dust.length; ++j) {
                    if (p.dust[j].token == outTok) {
                        keep = p.dust[j].amount;
                        break;
                    }
                }
            }
            uint256 take = h.params | (inTok == p.tokenIn ? FROM_PAYER : 0) | (outTok == p.tokenOut ? TO_RECIPIENT : 0);
            r.hops[i] = RouteHop(h.c, take, keep, h.list);
        }
    }

    function _n(string memory tag, uint256 n) internal pure returns (string memory) {
        return string.concat(tag, "_", vm.toString(n));
    }

    /// Exact in, sell E = n x 2e12 - 1e4 B (FOK maxLeft 0) with amountIn E + 5,555: the payer pays E.
    function _sellBase(uint256 n) internal {
        uint256 e = n * ORDER - 1e4;
        uint256 s = vm.snapshotState();
        bytes memory list = _ladder(true, n, ORDER);
        _direct(_n("sell_base", n), c, _fok(false, e, W, 0), list);
        vm.revertToState(s);
        list = _ladder(true, n, ORDER);
        _route(
            _n("sell_base", n),
            _sp(
                address(base),
                address(quote),
                false,
                e + 5_555,
                0,
                _d(address(base), 5_555),
                _one(_hop(c, _fok(false, e, 0, 0), list))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Exact in, spend up to Q = n x 2e12 x 2.34 in quote mode: a take of what a spend of Q pays (FOK maxLeft 0), with
    /// amountIn Q; the payer pays that.
    function _buyQuote(uint256 n) internal {
        uint256 a = n * ORDER * 234 / 100;
        uint256 s = vm.snapshotState();
        bytes memory list = _ladder(false, n, ORDER);
        (, uint256 paid) = _direct("", c, OloOps.takeW(true, a, W | QM), list);
        vm.revertToState(s);
        list = _ladder(false, n, ORDER);
        _direct(_n("buy_quote", n), c, _fok(true, paid, W | QM, 0), list);
        vm.revertToState(s);
        list = _ladder(false, n, ORDER);
        _route(
            _n("buy_quote", n),
            _sp(
                address(quote),
                address(base),
                false,
                a,
                0,
                _d(address(quote), a - paid),
                _one(_hop(c, _fok(true, paid, QM, 0), list))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Exact out, at least X = n x 2e12 - 4,445 B: a take of B' = n x 2e12 (maxLeft 4,445), with amountIn its cost +
    /// 1e6; the recipient receives all the take buys and the payer pays its cost alone.
    function _buyBase(uint256 n) internal {
        uint256 bp = n * ORDER;
        uint256 s = vm.snapshotState();
        bytes memory list = _ladder(false, n, ORDER);
        (, uint256 cost) = _direct(_n("buy_base", n), c, _fok(true, bp, W, 4_445), list);
        vm.revertToState(s);
        list = _ladder(false, n, ORDER);
        _route(
            _n("buy_base", n),
            _sp(
                address(quote),
                address(base),
                true,
                cost + 1e6,
                bp - 4_445,
                _d(address(base), 4_445),
                _one(_hop(c, _fok(true, bp, 0, 4_445), list))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Exact out in quote: a quote-mode sell of Y = n x 2e12 x 2.34 Q receiving R (maxLeft Y - R), with amountOut
    /// R - 777 and amountIn the B sold + 1e6; the recipient receives all the take gives and the payer pays the B it
    /// sells alone.
    function _sellQuote(uint256 n) internal {
        uint256 y = n * ORDER * 234 / 100;
        uint256 s = vm.snapshotState();
        bytes memory list = _ladder(true, n, ORDER);
        (uint256 sold, uint256 got) = _direct("", c, OloOps.takeW(false, y, W | QM), list);
        vm.revertToState(s);
        list = _ladder(true, n, ORDER);
        _direct(_n("sell_quote", n), c, _fok(false, y, W | QM, y - got), list);
        vm.revertToState(s);
        list = _ladder(true, n, ORDER);
        _route(
            _n("sell_quote", n),
            _sp(
                address(base),
                address(quote),
                true,
                sold + 1e6,
                got - 777,
                _d(address(quote), y - got + 777),
                _one(_hop(c, _fok(false, y, QM, y - got), list))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// A swap to its sender (exact in, one order), from an address as dense as a wallet's (`makeAddr`: no zero byte,
    /// where alice's has 17): the recipient named, then 0, which the router reads as the sender. The same take; the call
    /// data 20 nonzero bytes apart (16 gas each, a zero byte 4).
    function test_gas_recipient_self() public {
        address self = makeAddr("self");
        _fund(self);
        uint256 e = ORDER - 1e4;
        uint256 s = vm.snapshotState();
        Swap memory w = Swap(
            address(base),
            address(quote),
            e + 5_555,
            0,
            self,
            block.timestamp,
            false,
            MarketWord.unwrap(c),
            _fok(false, e, 0, 0),
            _ladder(true, 1, ORDER)
        );
        vm.prank(self);
        _send(router, _swapData(w), 0);
        _log("router_sell_base_1_to_self_named");
        vm.revertToState(s);
        w.list = _ladder(true, 1, ORDER);
        w.recipient = address(0);
        vm.prank(self);
        _send(router, _swapData(w), 0);
        _log("router_sell_base_1_to_self_zero");
        vm.revertToState(s);
    }

    function test_gas_one_hop() public {
        uint256[3] memory ns = [uint256(1), 5, 20];
        for (uint256 i; i < 3; ++i) {
            _sellBase(ns[i]);
            _buyQuote(ns[i]);
            _buyBase(ns[i]);
            _sellQuote(ns[i]);
        }
    }

    /// Exact in quote over batch slots of four asks: one slot, five slots.
    function test_gas_slots() public {
        uint256[2] memory ks = [uint256(1), 5];
        for (uint256 i; i < 2; ++i) {
            uint256 k = ks[i];
            string memory tag = _n("buy_quote_slots", k);
            uint256 a = 4 * k * ORDER * 234 / 100;
            uint256 s = vm.snapshotState();
            bytes memory list = _slots(k);
            (, uint256 paid) = _direct("", c, OloOps.takeW(true, a, W | QM), list);
            vm.revertToState(s);
            list = _slots(k);
            _direct(tag, c, _fok(true, paid, W | QM, 0), list);
            vm.revertToState(s);
            list = _slots(k);
            _route(
                tag,
                _sp(
                    address(quote),
                    address(base),
                    false,
                    a,
                    0,
                    _d(address(quote), a - paid),
                    _one(_hop(c, _fok(true, paid, QM, 0), list))
                ),
                0
            );
            vm.revertToState(s);
        }
    }

    /// Two hops exact in, B -> Q -> C, against two direct takes.
    function test_gas_two_hops() public {
        uint256 s = vm.snapshotState();
        (, uint256 got) = _direct("two_hops_0", c, _fok(false, 1_110_000, W, 0), _l(oBid));
        _direct("two_hops_1", cN, _fok(true, got, W | QM, 7_322), _l(oC));
        vm.revertToState(s);
        // the same two takes in one transaction from a contract wallet funded and approved as the direct taker is, the
        // second paying C to the recipient (made here, after the snapshot: no other row's addresses move)
        TwoTakeWallet wallet = new TwoTakeWallet();
        _give(address(wallet), address(base), 1e24);
        _give(address(wallet), address(quote), 1e24);
        _approve(address(wallet), address(base), address(book));
        _approve(address(wallet), address(quote), address(book));
        wallet.twoTakes(
            book,
            OloOps.key(c),
            _l(oBid),
            OloOps.tagW(c, _fok(false, 1_110_000, W, 0)),
            OloOps.key(cN),
            _l(oC),
            OloOps.tagW(cN, _fok(true, 0, W | QM, 7_322)),
            rcpt
        );
        _log("wallet_two_hops");
        vm.revertToState(s);
        _route(
            "two_hops",
            _sp(
                address(base),
                address(tokC),
                false,
                1_111_000,
                0,
                _d(address(base), 1_000, address(quote), 7_322),
                _two(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)), _hop(cN, _fok(true, 0, QM, 7_322), _l(oC)))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Two hops on one market, one a version: M's fee set to 100 ppm (version 2) and a bid of 5e12 at TB rests
    /// there; an explicit sell of 1,110,000 B into version 1's bid, then an auto sell of the rest into version 2's,
    /// against two direct takes.
    function test_gas_two_versions() public {
        book.setMarketFee(m, 100, 0);
        MarketWord c2 = book.configOf(m);
        Rest memory b2 = _rest(c, true, TB, 5e12);
        uint256 s = vm.snapshotState();
        _direct("two_versions_0", c, _fok(false, 1_110_000, W, 0), _l(oBid));
        _direct("two_versions_1", c2, _fok(false, 1_110_000, W, 0), _l(b2));
        vm.revertToState(s);
        _route(
            "two_versions",
            _sp(
                address(base),
                address(quote),
                false,
                2_222_000,
                0,
                _d(address(base), 2_000),
                _two(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)), _hop(c2, _fok(false, 0, 0, 2_000), _l(b2)))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Two hops on two markets of one pair: M, then a second B/Q market listed at 100 ppm with a bid of 5e12 at TB;
    /// the swap and the direct takes of test_gas_two_versions.
    /// Split then merge: base -> quote across two versions of M, then quote -> C once (flags: three takes).
    function test_gas_split_merge() public {
        book.setMarketFee(m, 100, 0);
        MarketWord c2 = book.configOf(m);
        Rest memory b2 = _rest(c, true, TB, 5e12);
        uint256 s = vm.snapshotState();
        Route memory r =
            Route(address(base), address(tokC), 2_220_000, 0, rcpt, block.timestamp, false, new RouteHop[](3));
        uint256 fromPayer = FROM_PAYER;
        r.hops[0] = RouteHop(MarketWord.unwrap(c), _fok(false, 1_110_000, 0, 0) | fromPayer, 100_000, _l(oBid));
        r.hops[1] = RouteHop(MarketWord.unwrap(c2), _fok(false, 0, 0, 0) | fromPayer, 100_000, _l(b2));
        r.hops[2] = RouteHop(MarketWord.unwrap(cN), _fok(true, 0, QM, 100_000) | TO_RECIPIENT, 0, _l(oC));
        bytes memory data = _routeData(r);
        vm.prank(alice);
        _send(router, data, 0);
        _log("router_split_merge");
        vm.revertToState(s);
    }

    function test_gas_two_markets() public {
        MarketWord c3 = _list(address(base), address(quote), 100, 6, 1);
        Rest memory b3 = _rest(c3, true, TB, 5e12);
        uint256 s = vm.snapshotState();
        _direct("two_markets_0", c, _fok(false, 1_110_000, W, 0), _l(oBid));
        _direct("two_markets_1", c3, _fok(false, 1_110_000, W, 0), _l(b3));
        vm.revertToState(s);
        _route(
            "two_markets",
            _sp(
                address(base),
                address(quote),
                false,
                2_222_000,
                0,
                _d(address(base), 2_000),
                _two(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)), _hop(c3, _fok(false, 0, 0, 2_000), _l(b3)))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// Native ETH in and out, against direct wallet takes of WETH.
    function test_gas_eth() public {
        uint256 s = vm.snapshotState();
        _direct("eth_in", cW, _fok(false, 1_234_567_890_000_000_000, W, 0), _l(oWB));
        vm.revertToState(s);
        uint256 v = 1_234_567_890_123_456_789;
        _route(
            "eth_in",
            _sp(
                address(weth),
                address(quote),
                false,
                v,
                0,
                _d(address(weth), 123_456_789),
                _one(_hop(cW, _fok(false, 1_234_567_890_000_000_000, 0, 0), _l(oWB)))
            ),
            v
        );
        vm.revertToState(s);
        // the same with msg.value exactly what the take sells: nothing to send back
        uint256 x = 1_234_567_890_000_000_000;
        _route(
            "eth_in_exact",
            _sp(
                address(weth),
                address(quote),
                false,
                x,
                0,
                _d(address(weth), 0),
                _one(_hop(cW, _fok(false, x, 0, 0), _l(oWB)))
            ),
            x
        );
        vm.revertToState(s);
        _direct("eth_out", cW, _fok(true, 1_234_567_900_000_000_000, W, 9_876_543_211), _l(oWA));
        vm.revertToState(s);
        Plan memory p = _sp(
            address(quote),
            address(weth),
            true,
            3_100_000_000,
            v,
            _d(address(weth), 9_876_543_211),
            _one(_hop(cW, _fok(true, 1_234_567_900_000_000_000, 0, 9_876_543_211), _l(oWA)))
        );
        p.unwrapOut = true;
        _route("eth_out", p, 0);
        vm.revertToState(s);
    }

    /// The one-order exact-in sell with and without 1,000 B of dust to keep: a one-take swap keeps and refunds nothing
    /// (the payer pays what the take paid), so the two rows match.
    function test_gas_refund() public {
        uint256 s = vm.snapshotState();
        _route(
            "sell_base_kept",
            _sp(
                address(base),
                address(quote),
                false,
                1_111_000,
                0,
                _d(address(base), 1_000),
                _one(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)))
            ),
            0
        );
        vm.revertToState(s);
        _route(
            "sell_base_refund",
            _sp(
                address(base),
                address(quote),
                false,
                1_111_000,
                0,
                _none(),
                _one(_hop(c, _fok(false, 1_110_000, 0, 0), _l(oBid)))
            ),
            0
        );
        vm.revertToState(s);
    }

    /// The permit entries: a sell of E = 1,110,000 of a permit token (P / Q, 50 ppm, a bid of 5e12 at TB) signed for
    /// exactly E, through swapWithPermit (`router_permit`) and swapRouteWithPermit as one hop (`route1_permit`). In the
    /// warm rows the signer made one permit swap before (its balance and nonce written, the market's slots warm).
    function test_gas_permit() public {
        MockPermitERC20 pt = new MockPermitERC20("Permit", "PRM", 6);
        MarketWord cp = _list(address(pt), address(quote), 50, 6, 1);
        (address signer, uint256 pk) = makeAddrAndKey("signer");
        pt.mint(signer, 1e12);
        uint256 e = 1_110_000;
        uint256 amounts = _amounts(e, 0);
        uint256 dest = _dest(rcpt, block.timestamp, false);
        uint256 nonce;
        if (_warmPermit()) {
            Rest memory b0 = _rest(cp, true, TB, 5e12);
            _permitSwap(pt, pk, signer, nonce++, _fok(false, e, 0, 0), cp, _l(b0));
        }
        Rest memory bid = _rest(cp, true, TB, 5e12);
        uint256 s = vm.snapshotState();
        _permitSwap(pt, pk, signer, nonce, _fok(false, e, 0, 0), cp, _l(bid));
        _log("router_permit");
        vm.revertToState(s);
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(pk, pt.digest(signer, address(router), e, nonce, block.timestamp));
        RouteHop[] memory hops = new RouteHop[](1);
        hops[0] = RouteHop(MarketWord.unwrap(cp), _fok(false, e, 0, 0) | FROM_PAYER | TO_RECIPIENT, 0, _l(bid));
        bytes memory data = abi.encodeCall(
            IOloRouter.swapRouteWithPermit,
            (amounts, dest, _packHops(hops), IOloRouter.Permit(address(pt), e, block.timestamp, v, r, ss))
        );
        vm.prank(signer);
        _send(router, data, 0);
        _log("route1_permit");
        vm.revertToState(s);
    }

    /// One swapWithPermit of `signer`'s, its permit for exactly the take's amount at `nonce`.
    function _permitSwap(
        MockPermitERC20 pt,
        uint256 pk,
        address signer,
        uint256 nonce,
        uint256 take,
        MarketWord cp,
        bytes memory list
    ) internal {
        uint256 e = (take >> 1) & ((1 << 112) - 1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, pt.digest(signer, address(router), e, nonce, block.timestamp));
        bytes memory data = abi.encodeCall(
            IOloRouter.swapWithPermit,
            (
                MarketWord.unwrap(cp),
                take,
                _amounts(e, 0),
                _dest(rcpt, block.timestamp, false),
                list,
                IOloRouter.Permit(address(pt), e, block.timestamp, v, r, s)
            )
        );
        vm.prank(signer);
        _send(router, data, 0);
    }

    /// Whether the permit rows run after a first permit swap (the warm rows).
    function _warmPermit() internal pure virtual returns (bool) {
        return true;
    }

    /// Anyone sweeps B to the book's fee recipient: the book account; with a wallet balance too.
    function test_gas_sweep() public {
        uint256 s = vm.snapshotState();
        router.sweepToFees(address(base));
        _log("sweep_account");
        vm.revertToState(s);
        base.mint(address(router), 777);
        router.sweepToFees(address(base));
        _log("sweep_account_wallet");
        vm.revertToState(s);
    }
}

/// The same rows on a fresh router and recipient, as `first_<row>`. A one-take swap leaves the router nothing, so the
/// only first write is the recipient's first balance of tokenOut: 17,100 over the warm row (none for native ETH out,
/// the recipient holding ETH), which the direct taker, funded with every token, does not pay. A route that keeps an
/// intermediate's dust also writes the router's account of it: 34,200 over the warm row. Each direct take is the
/// taker's first and costs what its warm row does.
contract GasBenchRouterFirst is GasBenchRouter {
    function setUp() public override {
        _accounts();
    }

    function _row(string memory k) internal pure override returns (string memory) {
        return string.concat("first_", k);
    }

    function _warmPermit() internal pure override returns (bool) {
        return false;
    }
}
