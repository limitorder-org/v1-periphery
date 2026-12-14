// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterBase} from "../RouterBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {MarketWord} from "olobook/src/types/Market.sol";

/// The router's ledger (its assembly: docs/ASSEMBLY.md), through the shipped router: random routes of two to four hops
/// over the fixture's three markets and four tokens, each hop's input from the payer or from a token an earlier hop
/// left in the router's account, its output into the account or (the last) to the recipient, each with a random keep
/// and an explicit amount (so every hop runs and adds its keep). The router's account starts with a standing balance of
/// every token, as dust kept by earlier routes builds up. A route may revert (an amount past what the route holds, the
/// same token in and out); one that runs must keep the ledger's laws, per token:
/// - the router's account never ends below where it started: a route spends only what it put there;
/// - it grows by at most the token's keep (the largest among the hops that left it in the account);
/// - the sender is refunded only what lies beyond the keep, so a refund means the router kept exactly the keep;
/// - a token no hop left in the account is neither kept nor refunded;
/// and the recipient got what the router returned, the payer paid what it returned, at most amountIn, and the router's
/// wallets did not move. RouterLedgerTwin holds the blocks themselves to a reference; this holds what they decide.
contract OloRouterLedgerRoutesTest is RouterBase {
    /// N's bid, for the hops that sell C.
    Rest oNB;
    /// The fixture's tokens: B, Q, C, WETH.
    address[4] toks;
    /// The markets M (B / Q), N (C / Q), W (WETH / Q); the base token of each (an index into `toks`); its ask and bid.
    MarketWord[3] mkts;
    uint256[3] baseOf;
    Rest[3] asks;
    Rest[3] bids;

    uint256 constant Q = 1;
    uint256 constant WETH = 3;

    function setUp() public {
        _setUpRouter();
        oNB = _rest(cN, true, TC - 1000, 5e12);
        toks = [address(base), address(quote), address(tokC), address(weth)];
        mkts = [c, cN, cW];
        baseOf = [uint256(0), 2, 3];
        asks = [oAsk, oC, oWA];
        bids = [oBid, oNB, oWB];
        // the standing balance: 1,000 of each 6-decimal token, 1 WETH
        for (uint256 k; k < 4; ++k) {
            uint256 amt = k == WETH ? 1e18 : 1e9;
            _give(address(router), toks[k], amt);
            vm.startPrank(address(router));
            MockERC20(toks[k]).approve(address(book), amt);
            book.deposit(toks[k], amt);
            vm.stopPrank();
        }
    }

    function _rnd(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    /// A random route from `seed`: its hops, the payer's token and the recipient's, and per token the keep (the largest
    /// among the hops that leave it in the account) and whether any hop does.
    struct Drawn {
        Route r;
        uint256 inTok;
        uint256 outTok;
        uint256[4] keep;
        bool[4] inLedger;
    }

    function _draw(uint256 seed) internal view returns (Drawn memory d) {
        uint256 n = 2 + _rnd(seed, 0) % 3;
        d.inTok = _rnd(seed, 1) % 4;
        RouteHop[] memory hops = new RouteHop[](n);
        uint256 cur = d.inTok;
        uint256 amountIn;
        for (uint256 i; i < n; ++i) {
            uint256 w = _rnd(seed, 10 + i);
            // from the payer: the first hop, and now and then a later one (a split); its input is the payer's token
            bool fromPayer = i == 0 || w % 6 == 0;
            uint256 input = fromPayer ? d.inTok : cur;
            if (!fromPayer && (w >> 8) % 4 == 0) {
                // now and then a token an earlier hop left in the account, not the last one's
                uint256 pick = (w >> 16) % 4;
                for (uint256 k; k < 4; ++k) {
                    if (d.inLedger[(pick + k) % 4]) {
                        input = (pick + k) % 4;
                        break;
                    }
                }
            }
            // Q buys a base on any market; a base sells for Q on its own
            uint256 m = input == Q ? (w >> 24) % 3 : (input == 0 ? 0 : input == 2 ? 1 : 2);
            bool buy = input == Q;
            uint256 output = buy ? baseOf[m] : Q;
            // from the payer a large amount, from the account a small one (it may still be more than the route holds)
            uint256 amount = fromPayer
                ? (input == WETH ? 1e15 + (w >> 32) % 9e15 : 1e6 + (w >> 32) % 9e6)
                : (input == WETH ? 1 + (w >> 32) % 1e13 : 1 + (w >> 32) % 1e5);
            uint256 take = buy ? OloOps.takeW(true, amount, QM) : OloOps.takeW(false, amount, 0);
            bool toRecipient = i == n - 1;
            uint256 keep;
            if (!toRecipient) {
                uint256 kind = (w >> 96) % 3;
                keep = kind == 0 ? 0 : kind == 1 ? (w >> 104) % (output == WETH ? 1e13 : 1e5) : type(uint112).max;
                if (keep > d.keep[output]) d.keep[output] = keep;
                d.inLedger[output] = true;
            }
            hops[i] = _rh(mkts[m], take, fromPayer, toRecipient, keep, buy ? _l(asks[m]) : _l(bids[m]));
            if (fromPayer) amountIn += amount;
            cur = output;
        }
        d.outTok = cur;
        d.r = _rt(toks[d.inTok], toks[d.outTok], amountIn, 0, hops);
    }

    /// What the laws compare: the payer's wallet, the router's book account and wallet, per token.
    struct Bal {
        uint256[4] payer;
        uint256[4] acct;
        uint256[4] wallet;
        uint256 recipient;
    }

    function _bal(uint256 outTok) internal view returns (Bal memory b) {
        for (uint256 k; k < 4; ++k) {
            b.payer[k] = _balOf(toks[k], alice);
            b.acct[k] = _acct(toks[k]);
            b.wallet[k] = _balOf(toks[k], address(router));
        }
        b.recipient = _balOf(toks[outTok], rcpt);
    }

    /// Runs the route of `seed` and, if it ran, checks the laws. Returns whether it ran, the tokens its ledger held,
    /// and whether it refunded or kept anything.
    function _run(uint256 seed) internal returns (bool ran, uint256 entries, bool refunded, bool kept) {
        Drawn memory d = _draw(seed);
        Bal memory b = _bal(d.outTok);
        vm.prank(alice);
        bytes memory ret;
        (ran, ret) = address(router).call(_routeData(d.r));
        if (!ran) return (false, 0, false, false);
        (uint256 charged, uint256 received) = abi.decode(ret, (uint256, uint256));
        Bal memory a = _bal(d.outTok);
        assertLe(charged, d.r.amountIn, "charged within amountIn");
        assertEq(a.recipient - b.recipient, received, "the recipient got what the router returned");
        for (uint256 k; k < 4; ++k) {
            assertGe(a.acct[k], b.acct[k], "the route spent the router's standing balance");
            uint256 grew = a.acct[k] - b.acct[k];
            assertLe(grew, d.keep[k], "the router kept more than the keep");
            // the payer's wallet: less what it paid (in the payer's token), plus the refund
            int256 refund = int256(a.payer[k]) - int256(b.payer[k]) + (k == d.inTok ? int256(charged) : int256(0));
            assertGe(refund, 0, "the payer paid more than the router charged");
            if (refund > 0) {
                assertTrue(d.inLedger[k], "a refund of a token no hop left in the account");
                assertEq(grew, d.keep[k], "a refund while the router kept less than the keep");
                refunded = true;
            }
            if (grew > 0) kept = true;
            if (d.inLedger[k]) ++entries;
            assertEq(a.wallet[k], b.wallet[k], "the router's wallet moved");
        }
    }

    function testFuzz_random_routes_keep_the_ledgers_laws(uint256 seed) public {
        _run(seed);
    }

    /// The draws reach what the laws are about, in 64 seeds: routes that run, ledgers of two tokens or more (`_find`
    /// past its first entry), refunds and keeps.
    function test_random_routes_reach_the_ledger() public {
        uint256 runs;
        uint256 long;
        uint256 refunds;
        uint256 keeps;
        for (uint256 s; s < 64; ++s) {
            (bool ran, uint256 entries, bool refunded, bool kept) = _run(s);
            if (!ran) continue;
            ++runs;
            if (entries >= 2) ++long;
            if (refunded) ++refunds;
            if (kept) ++keeps;
        }
        emit log_named_uint("routes that ran", runs);
        emit log_named_uint("ledgers of two tokens or more", long);
        emit log_named_uint("routes that refunded", refunds);
        emit log_named_uint("routes that kept", keeps);
        assertGe(runs, 16, "routes that ran");
        assertGe(long, 8, "ledgers of two tokens or more");
        assertGe(refunds, 10, "routes that refunded");
        assertGe(keeps, 14, "routes that kept");
    }
}
