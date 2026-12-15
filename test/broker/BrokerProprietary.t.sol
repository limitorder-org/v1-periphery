// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloMarketPolicy} from "olobook/src/interfaces/IOloMarketPolicy.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {C_KEY_MASK, C_PROPRIETARY_FLAG, MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {Acts, Op, Ops} from "./BrokerTestLib.sol";

using MarketLib for MarketWord;

/// A policy by role. The book asks `admitted(marketId, msg.sender, isMaker)`.
contract RolePolicy is IOloMarketPolicy {
    mapping(address => bool) public maker;
    mapping(address => bool) public taker;

    function set(address who, bool canMake, bool canTake) external {
        maker[who] = canMake;
        taker[who] = canTake;
    }

    function admitted(uint32, address who, bool isMaker) external view returns (bool) {
        return isMaker ? maker[who] : taker[who];
    }
}

/// Broker on a proprietary market. The admitted address is the clone. Listing proprietary
/// markets stays on the book: listOpenAndRun calls listMarketQuote.
contract BrokerProprietaryTest is BrokerFixture {
    RolePolicy internal policy;
    uint32 internal pm;
    MarketWord internal pc;
    MarketWord internal pk;
    address internal raw = address(0x0A11);

    function setUp() public override {
        super.setUp();
        policy = new RolePolicy();
        book.setProprietaryListingAllowed(address(this), true);
        pm = book.listMarketQuoteProprietary(address(base), address(quote), 50, 6, 1, 0, address(policy));
        pc = book.configOf(pm);
        pk = OloOps.key(pc);
    }

    function test_open_place_maker_is_the_clone() public {
        uint32 pos = _pos();
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO));
        (,,,, address maker) = book.orderOf(c, pos);
        assertEq(maker, address(broker));
        assertFalse(OloOps.key(c).isProprietary());
    }

    function test_proprietary_key_keeps_bit_170() public view {
        assertTrue(pk.isProprietary());
        assertTrue(MarketWord.unwrap(pk) & C_PROPRIETARY_FLAG != 0);
        assertEq(MarketWord.unwrap(pc) & C_KEY_MASK, MarketWord.unwrap(pk));
        assertTrue(MarketWord.unwrap(OloOps.key(c)) & C_PROPRIETARY_FLAG == 0);
    }

    function test_cleared_proprietary_bit_is_unknown() public {
        MarketWord forged = MarketWord.wrap(MarketWord.unwrap(pk) ^ C_PROPRIETARY_FLAG);
        assertFalse(forged.isProprietary());
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.UnknownMarket.selector);
        broker.place(forged, OloOps.placeW(true, T, LOT, _pos(), SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet);
    }

    /// The book asks a word with bit 170 for the market's policy before it reads the key, and an open market admits
    /// no one that way: NotAdmitted, the place's pull reverted with it.
    function test_proprietary_bit_on_an_open_key_is_refused() public {
        MarketWord forged = MarketWord.wrap(MarketWord.unwrap(OloOps.key(c)) | C_PROPRIETARY_FLAG);
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.place(forged, OloOps.placeW(true, T, LOT, _pos(), SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet);
    }

    function test_owner_allowance_does_not_admit_the_clone() public {
        policy.set(account, true, true);
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.place(pk, OloOps.placeW(true, T, LOT, _pos(), SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet);
    }

    function test_admitted_clone_is_the_maker() public {
        policy.set(address(broker), true, false);
        uint32 pos = _pos();
        vm.prank(account);
        broker.place(pk, OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO));
        (,,,, address maker) = book.orderOf(pc, pos);
        assertEq(maker, address(broker));
        assertTrue(maker != account);
    }

    function test_delegate_does_not_become_the_admitted_address() public {
        address who = address(0xD1);
        vm.prank(account);
        broker.addDelegate(who, true, Acts.ALL, uint64(block.timestamp + 2 days));
        // Free balance, so the refusal is the book's admission and not a pull from the wallet.
        vm.prank(account);
        broker.depositToBook(address(quote), 10 * LOT);
        policy.set(who, true, true);
        vm.prank(who);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.place(pk, OloOps.placeW(true, T, LOT, _pos(), SettleFlags.AUTO));

        policy.set(address(broker), true, false);
        uint32 pos = _pos();
        vm.prank(who);
        broker.place(pk, OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO));
        (,,,, address maker) = book.orderOf(pc, pos);
        assertEq(maker, address(broker));
    }

    function test_bulk_place_uses_the_clone() public {
        policy.set(account, true, true);
        Op[] memory ops = new Op[](1);
        ops[0] =
            Op(OpKind.Place, MarketWord.unwrap(pk), OloOps.placeW(true, T, LOT, _pos(), SettleFlags.AUTO), 0, 0, "");
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));

        policy.set(address(broker), true, false);
        uint32 pos = _pos();
        ops[0].params = OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        (,,,, address maker) = book.orderOf(pc, pos);
        assertEq(maker, address(broker));
    }

    function test_taker_gate_is_the_clone() public {
        _rawAsk(LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(700, T));
        uint256 params = OloOps.tagW(pc, OloOps.takeW(true, LOT, SettleFlags.AUTO));
        policy.set(address(broker), true, false);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.take(pk, list, params);

        policy.set(address(broker), false, true);
        vm.prank(account);
        (uint256 baseOut,) = broker.take(pk, list, params);
        assertEq(baseOut, LOT);
        (, uint256 open,,,) = book.orderOf(pc, 700);
        assertEq(open, 0);
    }

    function test_revoke_blocks_modify_not_cancel_or_claim() public {
        policy.set(address(broker), true, false);
        uint32 bid = _pos();
        uint32 ask = _pos();
        vm.startPrank(account);
        broker.place(pk, OloOps.placeW(true, T, LOT, bid, SettleFlags.AUTO));
        broker.place(pk, OloOps.placeW(false, T + 2, LOT, ask, SettleFlags.AUTO));
        vm.stopPrank();
        policy.set(address(broker), false, false);

        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.amend(pk, OloOps.tagW(pc, OloOps.modifyW(bid, T, 2 * LOT, SettleFlags.AUTO)));

        vm.prank(account);
        broker.cancel(pk, OloOps.tagW(pc, OloOps.posW(bid, 0)), Settlement.Internal);
        (,,,, address maker) = book.orderOf(pc, bid);
        assertEq(maker, address(0));

        policy.set(raw, false, true);
        _fundRaw(false);
        vm.prank(raw);
        book.take(pk, OloOps.poolList(OloOps.poolEntry(ask, T + 2)), OloOps.tagW(pc, OloOps.takeW(true, LOT, 0)));
        uint256 quoteBefore = quote.balanceOf(account);
        vm.prank(account);
        broker.claim(pk, OloOps.tagW(pc, OloOps.posW(ask, 0)), Settlement.OwnerWallet);
        assertGt(quote.balanceOf(account), quoteBefore);
        assertEq(base.balanceOf(address(broker)), 0);
        assertEq(quote.balanceOf(address(broker)), 0);
    }

    function test_revoked_resting_maker_can_still_be_filled() public {
        policy.set(address(broker), true, false);
        uint32 pos = _pos();
        vm.prank(account);
        broker.place(pk, OloOps.placeW(true, T, 2 * LOT, pos, SettleFlags.AUTO));
        policy.set(address(broker), false, false);
        policy.set(raw, false, true);
        _fundRaw(true);
        vm.prank(raw);
        book.take(pk, OloOps.poolList(OloOps.poolEntry(pos, T)), OloOps.tagW(pc, OloOps.takeW(false, LOT, 0)));
        (, uint256 open,,,) = book.orderOf(pc, pos);
        assertEq(open, LOT);
        (,,,, address maker) = book.orderOf(pc, pos);
        assertEq(maker, address(broker));
    }

    function test_batch_post_asks_and_batch_cancel_does_not() public {
        policy.set(address(broker), false, false);
        uint256[3] memory post = OloOps.postW(true, 3, T - 10, LOT, 2);
        post[0] |= uint256(SettleFlags.AUTO) << 20; // the batch's flags byte: the escrow from the wallet
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.manageBatch(pk, post[0], [post[1], post[2]], Settlement.Internal);

        policy.set(address(broker), true, false);
        vm.prank(account);
        broker.manageBatch(pk, post[0], [post[1], post[2]], Settlement.Internal);
        (uint256 word, uint256 set) = book.batchOf(pc, address(broker), 3);
        assertGt(set, 0);
        assertGt(word, 0);

        policy.set(address(broker), false, false);
        uint256[3] memory cancel = OloOps.maskW(OloOps.CANCEL, 3, 0, 0x3);
        uint256 quoteBefore = quote.balanceOf(account);
        vm.prank(account);
        broker.manageBatch(pk, OloOps.tagW(pc, cancel[0]), [cancel[1], cancel[2]], Settlement.OwnerWallet);
        assertGt(quote.balanceOf(account), quoteBefore);
        assertEq(quote.balanceOf(address(broker)), 0);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        broker.manageBatch(pk, OloOps.tagW(pc, cancel[0]), [cancel[1], cancel[2]], Settlement.Internal);
    }

    function test_take_then_rest_asks_taker_then_maker() public {
        _rawAsk(LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(700, T));
        uint32 restPos = _pos();
        uint256 params = OloOps.tagW(pc, OloOps.restW(true, 3 * LOT, T, SettleFlags.AUTO, restPos));
        policy.set(address(broker), true, true);
        policy.set(address(broker), false, true);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        broker.takeThenRest(pk, list, params);
        (, uint256 open,,,) = book.orderOf(pc, 700);
        assertEq(open, LOT, "a refused rest fills nothing");

        policy.set(address(broker), true, true);
        vm.prank(account);
        (uint256 got,, uint256 rested,) = broker.takeThenRest(pk, list, params);
        assertEq(got, LOT);
        assertEq(rested, 2 * LOT);
        (,,,, address maker) = book.orderOf(pc, restPos);
        assertEq(maker, address(broker));
    }

    function test_owner_lister_does_not_make_the_clone_a_lister() public {
        vm.prank(address(broker));
        vm.expectRevert(IOloBookBase.NotProprietaryLister.selector);
        book.listMarketQuoteProprietary(address(base), address(quote), 70, 6, 1, 0, address(policy));
        vm.prank(account);
        vm.expectRevert(IOloBookBase.NotProprietaryLister.selector);
        book.listMarketQuoteProprietary(address(base), address(quote), 70, 6, 1, 0, address(policy));

        book.setProprietaryListingAllowed(account, true);
        vm.prank(address(broker));
        vm.expectRevert(IOloBookBase.NotProprietaryLister.selector);
        book.listMarketQuoteProprietary(address(base), address(quote), 70, 6, 1, 0, address(policy));
        vm.prank(account);
        uint32 id = book.listMarketQuoteProprietary(address(base), address(quote), 70, 6, 1, 0, address(policy));
        assertTrue(book.configOf(id).isProprietary());
        assertEq(book.proprietaryMarketPolicy(id), address(policy));
        assertTrue(book.canListProprietaryMarkets(account));
        assertFalse(book.canListProprietaryMarkets(address(broker)));
    }

    function test_list_and_bulk_stamps_an_open_key() public {
        MockERC20 base2 = new MockERC20("Base P", "BP", 6);
        MockERC20 quote2 = new MockERC20("Quote P", "QP", 6);
        base2.mint(account, 10 * LOT);
        vm.prank(account);
        base2.approve(address(broker), type(uint256).max);
        Op[] memory ops = new Op[](1);
        uint32 pos = 9;
        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(false, T, LOT, pos, SettleFlags.AUTO), 0, 0, "");
        vm.prank(account);
        (uint32 id, MarketWord k) =
            broker.listOpenAndRun(address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal);
        assertFalse(k.isProprietary());
        assertTrue(MarketWord.unwrap(k) & C_PROPRIETARY_FLAG == 0);
        assertEq(MarketWord.unwrap(book.configOf(id)) & C_KEY_MASK, MarketWord.unwrap(k));
        (,,,, address maker) = book.orderOf(book.configOf(id), pos);
        assertEq(maker, address(broker));
    }

    /// `baseToken` funds the raw address with base (to sell into a bid) or quote (to buy an ask).
    function _fundRaw(bool baseToken) internal {
        if (baseToken) {
            base.mint(raw, 100 * LOT);
            vm.startPrank(raw);
            base.approve(address(book), type(uint256).max);
            book.deposit(address(base), 100 * LOT);
            vm.stopPrank();
        } else {
            quote.mint(raw, 100 * LOT);
            vm.startPrank(raw);
            quote.approve(address(book), type(uint256).max);
            book.deposit(address(quote), 100 * LOT);
            vm.stopPrank();
        }
    }

    function _rawAsk(uint256 amount) internal {
        policy.set(raw, true, false);
        _fundRaw(true);
        vm.prank(raw);
        book.place(pk, OloOps.placeW(false, T, amount, 700, 0));
    }
}
