// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterBase} from "../RouterBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IOloRouter} from "../../src/router/IOloRouter.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";

/// OloRouter's assembly (docs/ASSEMBLY.md), held through its entries: its blocks are private, and a router call's
/// memory is the router's own, so no test can arm it with junk. What a caller does control is held here: the calldata
/// around what the blocks read (`_hop`'s packed reads and `_takeAndPay`'s copy of the list), a last hop cut short, and
/// the route shape the other tests never send, a hop from and to the router's account (`_take`, and a ledger of two
/// tokens, so `_find` steps past its first entry). Every route runs through `_routeAs`: the payer pays what the router
/// charged, the recipient gets what it received, the router's account grows by at most the signed keep.
contract OloRouterAsmTest is RouterBase {
    uint256 constant E = 1_110_000;
    /// A packed hop's head: C 32 | take 32 | keep 14 | the list's length 2.
    uint256 constant HOP_HEAD = 80;
    /// N's bid: what the third hop sells C into.
    Rest oNB;

    function setUp() public {
        _setUpRouter();
        oNB = _rest(cN, true, TC - 1000, 5e12);
    }

    /// B to Q from the payer into the router's account; Q to C from the account into the account, over `midList`
    /// (the router's account-mode `take`); C to Q from the account to the recipient.
    function _threeHops(uint256 keepQ, uint256 keepC, bytes memory midList) internal view returns (Route memory) {
        return _rt(
            address(base),
            address(quote),
            E,
            1,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, false, keepQ, _l(oBid)),
                _rh(cN, OloOps.takeW(true, 0, QM), false, false, keepC, midList),
                _rh(cN, OloOps.takeW(false, 0, 0), false, true, 0, _l(oNB))
            )
        );
    }

    // ============================================================ a hop from and to the router's account

    /// The middle hop runs the book's account-mode `take` (once: the other two are `takeAndPay`), and the ledger holds
    /// two tokens: the third hop finds C past Q. With a keep of 0 nothing stays in the router's account.
    function test_a_hop_from_and_to_the_routers_account() public {
        uint256 acctQ = _acct(address(quote));
        uint256 acctC = _acct(address(tokC));
        _accountHop(0);
        assertEq(_acct(address(quote)), acctQ, "no Q kept");
        assertEq(_acct(address(tokC)), acctC, "no C kept: the third hop sold what the second bought");
    }

    /// The same with a keep of 2^112 - 1 on both held tokens: what is left stays, within the keep (`_routeAs`).
    function test_a_hop_from_and_to_the_routers_account_keeps_within_keep() public {
        _accountHop(type(uint112).max);
    }

    function _accountHop(uint256 keep) internal {
        vm.expectCall(address(book), abi.encodePacked(IOloBookCore.take.selector), 1);
        (uint256 charged, uint256 received) = _routeAs(alice, _threeHops(keep, keep, _l(oC)), 0);
        assertEq(charged, E, "charged");
        assertGt(received, 0, "received");
    }

    /// The book's revert from the account-mode `take` reaches the caller as the book gave it (`_take` bubbles it).
    function test_the_account_take_bubbles_the_books_revert() public {
        Route memory r = _threeHops(0, 0, hex"00");
        vm.prank(alice);
        vm.expectRevert(IOloBookBase.BadTakeList.selector);
        _send(router, _routeData(r), 0);
    }

    // ============================================================ the calldata around what the blocks read

    /// `data` with the 32-byte padding after the dynamic bytes at `at` (`len` long) filled from `junk`, and `junk`
    /// after the call data.
    function _junkAfter(bytes memory data, uint256 at, uint256 len, bytes memory junk)
        internal
        pure
        returns (bytes memory)
    {
        uint256 end = at + (len + 31) / 32 * 32;
        for (uint256 i = at + len; i < end; ++i) {
            data[i] = junk.length != 0 ? junk[i % junk.length] : bytes1(0xff);
        }
        return bytes.concat(data, junk);
    }

    /// Junk in the hops' padding and after the call data changes nothing a route does: its return, the payer's and
    /// the recipient's balances, the router's account. The packed reads (`_hop`) stop at the hops' end.
    function testFuzz_junk_after_the_hops_changes_nothing(bytes memory junk) public {
        Route memory r = _threeHops(1e5, 1e5, _l(oC));
        bytes memory data = _routeData(r);
        uint256 len = _packHops(r.hops).length;
        uint256 id = vm.snapshotState();
        vm.prank(alice);
        (uint256 charged, uint256 received) = _send(router, data, 0);
        uint256[4] memory want = _state();
        vm.revertToState(id);
        // swapRoute(amounts, dest, hops): the hops' bytes after the selector, two words, their offset and length
        bytes memory dirty = _junkAfter(data, 4 + 0x80, len, junk);
        vm.prank(alice);
        (uint256 charged2, uint256 received2) = _send(router, dirty, 0);
        uint256[4] memory got = _state();
        assertEq(charged2, charged, "charged");
        assertEq(received2, received, "received");
        for (uint256 i; i < 4; ++i) {
            assertEq(got[i], want[i], "the balances");
        }
    }

    /// Junk in the list's padding and after the call data changes nothing a swap does: `_takeAndPay` copies the
    /// list's own bytes, no more.
    function testFuzz_junk_after_the_list_changes_nothing(bytes memory junk) public {
        Swap memory s = _sw(address(base), address(quote), E, 1, c, _fok(false, E, 0, 0), _l(oBid));
        bytes memory data = _swapData(s);
        uint256 id = vm.snapshotState();
        vm.prank(alice);
        (uint256 charged, uint256 received) = _send(router, data, 0);
        uint256[4] memory want = _state();
        vm.revertToState(id);
        // swap(c, take, amounts, dest, list): the list's bytes after the selector, four words, its offset and length
        bytes memory dirty = _junkAfter(data, 4 + 0xc0, s.list.length, junk);
        vm.prank(alice);
        (uint256 charged2, uint256 received2) = _send(router, dirty, 0);
        uint256[4] memory got = _state();
        assertEq(charged2, charged, "charged");
        assertEq(received2, received, "received");
        for (uint256 i; i < 4; ++i) {
            assertEq(got[i], want[i], "the balances");
        }
    }

    /// A last hop cut short, its head or its list, with the missing bytes right after the hops in the call data (then
    /// junk): `_hop` reads its head's words past the hops' end before it checks, and the check refuses the hop
    /// (BadHop) whatever those bytes are, so the bytes that would complete it are never used.
    function testFuzz_a_short_last_hop_reads_nothing_past_the_hops(uint256 cut, bytes memory junk) public {
        Route memory r = _threeHops(0, 0, _l(oC));
        bytes memory full = _packHops(r.hops);
        uint256 lastLen = HOP_HEAD + r.hops[2].list.length;
        uint256 lastAt = full.length - lastLen;
        // the last hop keeps 1 to lastLen - 1 of its bytes
        uint256 cutAt = lastAt + 1 + cut % (lastLen - 1);
        bytes memory hops = new bytes(cutAt);
        for (uint256 i; i < cutAt; ++i) {
            hops[i] = full[i];
        }
        bytes memory data = abi.encodeCall(
            IOloRouter.swapRoute, (_amounts(r.amountIn, r.amountOut), _dest(rcpt, block.timestamp, false), hops)
        );
        // the call data up to the hops' end, then the bytes that would complete the hop, then junk
        bytes memory head = new bytes(4 + 0x80 + cutAt);
        for (uint256 i; i < head.length; ++i) {
            head[i] = data[i];
        }
        bytes memory rest = new bytes(full.length - cutAt);
        for (uint256 i; i < rest.length; ++i) {
            rest[i] = full[cutAt + i];
        }
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 2));
        _send(router, bytes.concat(head, rest, junk), 0);
    }

    /// What a swap can move: the recipient's Q, the payer's B, the router's book account of Q and of C.
    function _state() internal view returns (uint256[4] memory s) {
        s[0] = quote.balanceOf(rcpt);
        s[1] = base.balanceOf(alice);
        s[2] = _acct(address(quote));
        s[3] = _acct(address(tokC));
    }
}
