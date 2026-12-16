// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {MarketKey} from "../../src/libraries/MarketKey.sol";

/// The bulk entries' op stream (IBroker `runBulk`): what `_bulk` reads from it and what it refuses. The reads are
/// assembly (`_word` and the stream's offset; docs/ASSEMBLY.md), a take's list a Solidity slice: these tests hold them
/// through the entries, with junk in the call data around the stream.
contract BrokerOpStreamTest is BrokerFixture {
    uint256 internal k;

    function setUp() public override {
        super.setUp();
        k = MarketWord.unwrap(OloOps.key(c));
    }

    function _place(uint256 key, bool isBid, uint32 pos) internal pure returns (Op memory) {
        return Op(OpKind.Place, key, OloOps.placeW(isBid, T, LOT, pos, SettleFlags.AUTO), 0, 0, "");
    }

    /// A place, a take of a plain maker's ask (its list), a batch post and the place's cancel: every field the stream
    /// has (a key, a key left out, a list, two amount words), runnable in order from setUp's state.
    function _four() internal returns (Op[] memory ops) {
        address maker = _plain(T + 1000, false, LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T - 1000, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, true, 9, SettleFlags.AUTO, 0, orders);
        ops = new Op[](4);
        ops[0] = _place(k, false, 600);
        ops[1] = Op(
            OpKind.Take,
            k,
            OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO)),
            0,
            0,
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T + 1000))
        );
        ops[2] = Op(OpKind.Batch, k, OloOps.tagW(c, post[0]), post[1], post[2], "");
        ops[3] = Op(OpKind.Cancel, k, OloOps.tagW(c, OloOps.posW(600, 0)), 0, 0, "");
    }

    /// The stream's bytes for `ops`: a key, then three left out (SAME_KEY); the take's list after its 3-byte length.
    function test_theStreamIsAsDocumented() public {
        Op[] memory ops = _four();
        bytes memory s = Ops.pack(ops);
        uint256 listLength = ops[1].list.length;
        assertEq(s.length, 65 + (33 + 3 + listLength) + 97 + 33, "a key once, three ops on the key before");
        assertEq(uint8(s[0]), uint8(OpKind.Place), "the first op names its key");
        assertEq(uint8(s[65]), uint8(OpKind.Take) | 0x80, "SAME_KEY");
        vm.prank(account);
        broker.runBulk(Settlement.Internal, s);
        (,, uint256 filled,,) = book.orderOf(c, 600);
        assertEq(filled, 0, "placed and cancelled");
    }

    /// Keys of two markets, interleaved: each left out only after the same key.
    function test_aKeyIsLeftOutOnlyAfterTheSameKey() public {
        uint32 m2 = book.listMarketQuote(address(base), address(quote), 3_000, 6, 1, 0);
        uint256 k2 = MarketWord.unwrap(MarketKey.keyOf(book.configOf(m2)));
        Op[] memory ops = new Op[](4);
        ops[0] = _place(k, true, 610);
        ops[1] = _place(k, true, 611);
        ops[2] = _place(k2, true, 612);
        ops[3] = _place(k, true, 613);
        bytes memory s = Ops.pack(ops);
        assertEq(s.length, 65 + 33 + 65 + 65);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, s);
        assertEq(_maker(c, 610), address(broker));
        assertEq(_maker(c, 611), address(broker));
        assertEq(_maker(book.configOf(m2), 612), address(broker));
        assertEq(_maker(c, 613), address(broker));
    }

    function _maker(MarketWord mc, uint32 pos) internal view returns (address maker) {
        (,,,, maker) = book.orderOf(mc, pos);
    }

    /// A header byte whose low 7 bits name no kind (7 to 127), with or without SAME_KEY, is BadOps.
    function test_aHeaderOfNoKindIsBadOps() public {
        bytes memory first = Ops.pack(_one(_place(k, true, 620)));
        // 7 is a Stream (BrokerStream)
        for (uint256 h = 8; h < 128; ++h) {
            bytes memory named = bytes.concat(bytes1(uint8(h)), bytes32(k), bytes32(uint256(1)));
            vm.prank(account);
            vm.expectRevert(IBroker.BadOps.selector);
            broker.runBulk(Settlement.Internal, named);
            bytes memory after_ = bytes.concat(first, bytes1(uint8(h | 0x80)), bytes32(uint256(1)));
            vm.prank(account);
            vm.expectRevert(IBroker.BadOps.selector);
            broker.runBulk(Settlement.Internal, after_);
        }
    }

    function _one(Op memory op) internal pure returns (Op[] memory ops) {
        ops = new Op[](1);
        ops[0] = op;
    }

    /// The first op of `runBulk` or `relayBulk` with SAME_KEY names no key, and a key of 0 is none: BadOps.
    function test_aFirstOpWithNoKeyIsBadOps() public {
        bytes memory noKey = bytes.concat(bytes1(0x80), bytes32(OloOps.placeW(true, T, LOT, 621, SettleFlags.AUTO)));
        vm.prank(account);
        vm.expectRevert(IBroker.BadOps.selector);
        broker.runBulk(Settlement.Internal, noKey);
        vm.prank(account);
        vm.expectRevert(IBroker.BadOps.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(_one(_place(0, true, 621))));
        // signed as it is, it still names no key: the signature holds and the stream is refused
        uint256 pk = 0xBEEF;
        vm.prank(account);
        broker.addDelegate(vm.addr(pk), true, Acts.ALL, uint64(block.timestamp + 1 days));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, BrokerSig.digest(broker, Settlement.Internal, noKey, 1, 0, type(uint64).max));
        vm.expectRevert(IBroker.BadOps.selector);
        broker.relayBulk(Settlement.Internal, noKey, 1, type(uint64).max, 0, abi.encodePacked(r, s, v));
    }

    /// Every prefix of a four-op stream: one that ends on an op's boundary runs those ops, any other is BadOps, its last
    /// op cut short (in a header, a key, a params word, a list's length, a list, an amount word).
    function test_aStreamCutShortIsBadOps() public {
        Op[] memory ops = _four();
        bytes memory s = Ops.pack(ops);
        uint256[4] memory ends = [uint256(65), 65 + 36 + ops[1].list.length, 0, s.length];
        ends[2] = ends[1] + 97;
        uint256 snap = vm.snapshotState();
        for (uint256 len = 1; len <= s.length; ++len) {
            bytes memory prefix = new bytes(len);
            for (uint256 i; i < len; ++i) {
                prefix[i] = s[i];
            }
            bool boundary = len == ends[0] || len == ends[1] || len == ends[2] || len == ends[3];
            vm.prank(account);
            if (!boundary) vm.expectRevert(IBroker.BadOps.selector);
            broker.runBulk(Settlement.Internal, prefix);
            vm.revertToState(snap);
        }
    }

    /// `runBulk`'s call data with junk after the stream (in the ABI's padding and past the end): a stream cut short by
    /// one byte is still BadOps, the junk standing where its last byte was; a whole stream runs as it does clean.
    function test_junkAfterTheStreamChangesNothing() public {
        Op[] memory ops = _four();
        bytes memory s = Ops.pack(ops);
        bytes memory cut = new bytes(s.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = s[i];
        }
        vm.prank(account);
        (bool ok, bytes memory ret) = address(broker).call(_junkAfter(cut));
        assertFalse(ok);
        assertEq(bytes4(ret), IBroker.BadOps.selector, "cut short, junk after");
        uint256 snap = vm.snapshotState();
        vm.prank(account);
        broker.runBulk(Settlement.Internal, s);
        bytes32 clean = _state();
        vm.revertToState(snap);
        vm.prank(account);
        (ok,) = address(broker).call(_junkAfter(s));
        assertTrue(ok, "whole, junk after");
        assertEq(_state(), clean, "the same orders and balances");
    }

    /// `runBulk(Internal, s)` encoded, its padding and 64 bytes past it 0xff.
    function _junkAfter(bytes memory s) internal pure returns (bytes memory data) {
        data = abi.encodeCall(IBroker.runBulk, (Settlement.Internal, s));
        uint256 end = 4 + 96 + s.length;
        for (uint256 i = end; i < data.length; ++i) {
            data[i] = 0xff;
        }
        data = bytes.concat(data, new bytes(64));
        for (uint256 i = data.length - 64; i < data.length; ++i) {
            data[i] = 0xff;
        }
    }

    function _state() internal view returns (bytes32) {
        (uint256 tick, uint256 open, uint256 filled, bool isBid, address maker) = book.orderOf(c, 600);
        return keccak256(
            abi.encode(
                tick,
                open,
                filled,
                isBid,
                maker,
                book.balanceOf(baseId, address(broker)),
                book.balanceOf(quoteId, address(broker)),
                base.balanceOf(account),
                quote.balanceOf(account)
            )
        );
    }

    /// `listOpenAndRun` runs every op on the market it lists: a first op with SAME_KEY, an op naming another key (here
    /// the fixture's) and one naming the key 0 all land there.
    function test_listOpenAndRunUsesTheNewKey() public {
        bytes memory s = bytes.concat(
            bytes1(0x80),
            bytes32(OloOps.placeW(true, T, LOT, 630, SettleFlags.AUTO)),
            Ops.pack(_one(_place(k, true, 631))),
            Ops.pack(_one(_place(0, true, 632)))
        );
        vm.prank(account);
        (, MarketWord newKey) =
            broker.listOpenAndRun(address(base), address(quote), 3_000, 6, 1, 0, s, Settlement.Internal);
        MarketWord mc = book.configOf(uint32(MarketWord.unwrap(newKey) >> 224));
        assertEq(_maker(mc, 630), address(broker), "SAME_KEY first: the new key");
        assertEq(_maker(mc, 631), address(broker), "another key: ignored");
        assertEq(_maker(c, 631), address(0), "nothing on the key it named");
        assertEq(_maker(mc, 632), address(broker), "the key 0: ignored");
    }

    /// 64 ops run; a 65th is BulkTooLarge.
    function test_sixtyFourOpsAndNoMore() public {
        Op[] memory ops = new Op[](65);
        for (uint256 i; i < 65; ++i) {
            ops[i] = _place(k, true, uint32(700 + i));
        }
        bytes memory s65 = Ops.pack(ops);
        bytes memory s64 = new bytes(s65.length - 33);
        for (uint256 i; i < s64.length; ++i) {
            s64[i] = s65[i];
        }
        vm.prank(account);
        vm.expectRevert(IBroker.BulkTooLarge.selector);
        broker.runBulk(Settlement.Internal, s65);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, s64);
        assertEq(_maker(c, 763), address(broker));
    }

    /// A signature binds the stream's bytes: the same ops with every key written out are another stream, which the
    /// signature does not recover to the signer.
    function test_aSignatureBindsTheBytes() public {
        uint256 pk = 0xBEEF;
        vm.prank(account);
        broker.addDelegate(vm.addr(pk), true, Acts.ALL, uint64(block.timestamp + 1 days));
        Op[] memory ops = new Op[](2);
        ops[0] = _place(k, true, 640);
        ops[1] = _place(k, true, 641);
        bytes memory packed = Ops.pack(ops);
        bytes memory spelled = bytes.concat(Ops.pack(_one(ops[0])), Ops.pack(_one(ops[1])));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, BrokerSig.digest(broker, Settlement.Internal, packed, 1, 0, type(uint64).max));
        vm.expectRevert(IBroker.BadGeneration.selector);
        broker.relayBulk(Settlement.Internal, spelled, 1, type(uint64).max, 0, abi.encodePacked(r, s, v));
        broker.relayBulk(Settlement.Internal, packed, 1, type(uint64).max, 0, abi.encodePacked(r, s, v));
        assertEq(_maker(c, 641), address(broker));
    }
}
