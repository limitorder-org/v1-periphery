// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Acts, BrokerSig, Op, Ops, Streams} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {BrokerFactory} from "../../src/broker/BrokerFactory.sol";
import {ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {DelegateInit, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {FlipPolicy} from "../../src/hosting/IFlipStrategy.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// Frame gas, `forge test --isolate --match-contract GasBenchBrokerHosting -vv`.
/// Shared deployment (factory, implementation, flip implementation) is not a per-user cost. An operation that pulls
/// from the owner's wallet carries AUTO; one the clone's book account covers carries no settle flag.
/// The `book_` rows are the same operations sent to OloBook directly by a wallet, the cost the Broker adds to: what the
/// Broker pulls from its owner's wallet, the direct call settles with the wallet (SettleFlags.WALLET, a take's WALLET
/// mode); what the Broker keeps in its book account (Internal), the direct call keeps in the caller's account.
/// solc 0.8.38, via-IR, optimizer 120, cancun. The book underneath is the suite's book.
contract GasBenchBrokerHosting is BrokerFixture {
    function test_shared_factory() public {
        _newBrokerFactory(address(book));
        _logGas("shared_broker_factory_impl");
    }

    function test_shared_flip_factory() public {
        _newFlipFactory(address(book), address(factory));
        _logGas("shared_flip_factory_impl");
    }

    function test_clone_init() public {
        factory.create(address(0x1234));
        _logGas("per_user_clone_init");
    }

    function test_add_one_delegate() public {
        vm.prank(account);
        broker.addDelegate(address(0xD1), true, Acts.ALL, uint64(block.timestamp + 24 hours));
        _logGas("add_delegate");
    }

    function test_add_delegate_at_cap() public {
        vm.startPrank(account);
        for (uint256 i; i < 9; ++i) {
            broker.addDelegate(address(uint160(0xD10 + i)), true, Acts.ALL, uint64(1 + 10 days));
        }
        vm.stopPrank();
        vm.prank(account);
        broker.addDelegate(address(0xD1A), true, Acts.ALL, uint64(1 + 10 days));
        _logGas("add_delegate_tenth");
    }

    function test_direct_place() public {
        address maker = _maker();
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 700, 0));
        _logGas("baseline_direct_place");
    }

    function test_place_from_book() public {
        vm.prank(account);
        broker.depositToBook(address(quote), _qu(LOT, T));
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 701, 0));
        _logGas("broker_place_from_book");
    }

    function test_place_with_shortfall() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 702, SettleFlags.AUTO));
        _logGas("broker_place_shortfall");
    }

    function test_bulk_one_place() public {
        Op[] memory ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 703, SettleFlags.AUTO), 0, 0, ""
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_bulk_one_place");
    }

    function test_bulk_two_places() public {
        Op[] memory ops = new Op[](2);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 710, SettleFlags.AUTO), 0, 0, ""
        );
        ops[1] = Op(
            OpKind.Place,
            MarketWord.unwrap(OloOps.key(c)),
            OloOps.placeW(false, T + 2, LOT, 711, SettleFlags.AUTO),
            0,
            0,
            ""
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_bulk_two_places");
    }

    /// `n` bids on one side, each pulling its escrow from the wallet: as `n` operations of a bulk (a pull each), or as
    /// one Stream operation (one pull for the sum).
    function test_bulk_two_bids() public {
        _bulkBids(2, 720, "broker_bulk_two_bids");
    }

    function test_stream_two_bids() public {
        _streamBids(2, 730, "broker_stream_two_bids");
    }

    function test_bulk_eight_bids() public {
        _bulkBids(8, 740, "broker_bulk_eight_bids");
    }

    function test_stream_eight_bids() public {
        _streamBids(8, 750, "broker_stream_eight_bids");
    }

    function _bulkBids(uint256 n, uint32 from, string memory row) internal {
        Op[] memory ops = new Op[](n);
        for (uint256 i; i < n; ++i) {
            ops[i] = Op(
                OpKind.Place,
                MarketWord.unwrap(OloOps.key(c)),
                OloOps.placeW(true, T - i, LOT, from + uint32(i), SettleFlags.AUTO),
                0,
                0,
                ""
            );
        }
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas(row);
    }

    function _streamBids(uint256 n, uint32 from, string memory row) internal {
        bytes memory data = OloOps.header(c);
        for (uint256 i; i < n; ++i) {
            data = bytes.concat(data, OloOps.place(0, T - i, true, LOT, from + uint32(i)));
        }
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(true, data);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas(row);
    }

    function test_delegate_place_table_one() public {
        _delegatePlace(1, 720, "delegate_place_table_1");
    }

    function test_delegate_place_table_ten() public {
        _delegatePlace(10, 730, "delegate_place_table_10");
    }

    function test_claim_internal() public {
        _filled(704);
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(704, 0)), Settlement.Internal);
        _logGas("broker_claim_internal");
    }

    function test_claim_owner_wallet() public {
        _filled(705);
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(705, 0)), Settlement.OwnerWallet);
        _logGas("broker_claim_owner_wallet");
    }

    function test_cancel_internal() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 706, SettleFlags.AUTO));
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(706, 0)), Settlement.Internal);
        _logGas("broker_cancel_internal");
    }

    function test_cancel_owner_wallet() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 712, SettleFlags.AUTO));
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(712, 0)), Settlement.OwnerWallet);
        _logGas("broker_cancel_owner_wallet");
    }

    function test_modify_increase() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 713, SettleFlags.AUTO));
        uint256 params = OloOps.tagW(c, OloOps.modifyW(713, T, 2 * LOT, SettleFlags.AUTO));
        vm.prank(account);
        broker.amend(OloOps.key(c), params);
        _logGas("broker_modify_increase");
    }

    function test_take_shortfall() public {
        address maker = _plain(T, false, 2 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO));
        vm.prank(account);
        broker.take(OloOps.key(c), list, params);
        _logGas("broker_take_shortfall");
    }

    /// A take the clone's book account pays: its quote deposited first (a separate transaction), no settle flag. The
    /// base bought is credited to the clone's base account, written for the first time.
    function test_take_from_book() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 2 * _qu(LOT, T));
        address maker = _plain(T, false, 2 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        vm.prank(account);
        broker.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
        _logGas("broker_take_from_book");
    }

    /// A takeThenRest the clone's book account pays: the take and the rest's escrow from its quote deposited first.
    function test_take_then_rest_from_book() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 3 * _qu(LOT, T));
        address maker = _plain(T, false, LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        vm.prank(account);
        broker.takeThenRest(OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, 0, 751)));
        _logGas("broker_take_then_rest_from_book");
    }

    function test_quote_mode_take() public {
        address maker = _plain(T, false, 2 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        uint256 budget = _qu(LOT, T) + 1_000;
        vm.prank(account);
        broker.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.quoteW(true, budget, SettleFlags.AUTO)));
        _logGas("broker_take_quote_mode");
    }

    function test_deposit_topup() public {
        vm.prank(account);
        broker.depositToBook(address(quote), _qu(LOT, T));
        _logGas("broker_deposit_topup");
    }

    function test_book_list_market() public {
        MockERC20 base2 = new MockERC20("Bench Base", "BB", 6);
        MockERC20 quote2 = new MockERC20("Bench Quote", "BQ", 6);
        book.listMarketQuote(address(base2), address(quote2), 50, 6, 1, 0);
        _logGas("book_list_market_quote");
    }

    function test_list_and_bulk_one_place() public {
        MockERC20 base2 = new MockERC20("Bench Base 2", "BB2", 6);
        MockERC20 quote2 = new MockERC20("Bench Quote 2", "BQ2", 6);
        base2.mint(account, 10 * LOT);
        vm.prank(account);
        base2.approve(address(broker), type(uint256).max);
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(false, T, LOT, 7, SettleFlags.AUTO), 0, 0, "");
        vm.prank(account);
        broker.listOpenAndRun(address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal);
        _logGas("broker_list_and_bulk_one_place");
    }

    function test_create_with_flip_and_delegate() public {
        _createWith(true, true, 0, "create_with_flip_and_delegate");
    }

    function test_create_with_flip_only() public {
        _createWith(true, false, 0, "create_with_flip_only");
    }

    function test_create_with_delegate_only() public {
        _createWith(false, true, 0, "create_with_delegate_only");
    }

    function test_take_then_rest() public {
        address maker = _plain(T, false, LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        uint256 params = OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, SettleFlags.AUTO, 750));
        vm.prank(account);
        broker.takeThenRest(OloOps.key(c), list, params);
        _logGas("broker_take_then_rest_shortfall");
    }

    function test_batch_post_from_book() public {
        vm.prank(account);
        broker.depositToBook(address(base), 2 * LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, 1, 0, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        _logGas("broker_batch_post_from_book");
    }

    function test_batch_cancel_internal() public {
        vm.prank(account);
        broker.depositToBook(address(base), LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 2, 0, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), post[0], [post[1], post[2]], Settlement.Internal);
        uint256[4] memory none;
        uint256[3] memory cancel = OloOps.batchW(OloOps.CANCEL, false, 2, 0, 1, none);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, cancel[0]), [cancel[1], cancel[2]], Settlement.Internal);
        _logGas("broker_batch_cancel_internal");
    }

    /// The same batch cancel paid to the owner's wallet: the release is the operation's balance delta, withdrawn to
    /// the owner (`withdrawTo`).
    function test_batch_cancel_owner_wallet() public {
        vm.prank(account);
        broker.depositToBook(address(base), LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 2, 0, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), post[0], [post[1], post[2]], Settlement.Internal);
        uint256[4] memory none;
        uint256[3] memory cancel = OloOps.batchW(OloOps.CANCEL, false, 2, 0, 1, none);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, cancel[0]), [cancel[1], cancel[2]], Settlement.OwnerWallet);
        _logGas("broker_batch_cancel_owner_wallet");
    }

    function test_withdraw() public {
        vm.prank(account);
        broker.depositToBook(address(quote), _qu(LOT, T));
        vm.prank(account);
        broker.withdraw(address(quote), _qu(LOT, T));
        _logGas("broker_withdraw_to_owner");
    }

    /// A batch claim of one ask filled whole, its proceeds kept in the clone's account (Internal).
    function test_batch_claim_internal() public {
        _postAndFillSlot(true, 4);
        uint256[3] memory claim = OloOps.maskW(OloOps.CLAIM, 4, 0, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, claim[0]), [claim[1], claim[2]], Settlement.Internal);
        _logGas("broker_batch_claim_internal");
    }

    /// The same batch claim paid to the owner's wallet (OwnerWallet).
    function test_batch_claim_owner_wallet() public {
        _postAndFillSlot(true, 4);
        uint256[3] memory claim = OloOps.maskW(OloOps.CLAIM, 4, 0, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, claim[0]), [claim[1], claim[2]], Settlement.OwnerWallet);
        _logGas("broker_batch_claim_owner_wallet");
    }

    function test_set_paused() public {
        vm.prank(account);
        broker.setPaused(true);
        _logGas("broker_set_paused");
    }

    function test_set_paused_ten_delegates() public {
        vm.startPrank(account);
        for (uint256 i; i < 10; ++i) {
            broker.addDelegate(address(uint160(0xD10 + i)), true, Acts.ALL, uint64(1 + 10 days));
        }
        vm.stopPrank();
        vm.prank(account);
        broker.setPaused(true);
        _logGas("broker_set_paused_ten_delegates");
    }

    function test_update_delegate() public {
        address who = address(0xD1);
        uint16 act = Acts.ALL;
        vm.prank(account);
        broker.addDelegate(who, true, Acts.ALL, uint64(block.timestamp + 10 days));
        vm.prank(account);
        broker.updateDelegate(who, true, act, uint64(block.timestamp + 20 days));
        _logGas("broker_update_delegate");
    }

    function test_allow_market() public {
        address who = address(0xD1);
        uint16 act = Acts.ALL;
        vm.startPrank(account);
        broker.addDelegate(who, true, Acts.ALL, uint64(block.timestamp + 10 days));
        broker.updateDelegate(who, false, act, uint64(block.timestamp + 10 days));
        vm.stopPrank();
        vm.prank(account);
        broker.allowMarket(who, c.marketId(), true);
        _logGas("broker_allow_market");
    }

    function test_revoke_delegate() public {
        vm.prank(account);
        broker.addDelegate(address(0xD1), true, Acts.ALL, uint64(block.timestamp + 10 days));
        vm.prank(account);
        broker.revokeDelegate(address(0xD1));
        _logGas("broker_revoke_delegate");
    }

    function test_rescue_token() public {
        base.mint(address(broker), LOT);
        vm.prank(account);
        broker.rescueToken(address(base), LOT);
        _logGas("broker_rescue_token");
    }

    function test_batch_replace_from_book() public {
        vm.prank(account);
        broker.depositToBook(address(base), 2 * LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 3, 0, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), post[0], [post[1], post[2]], Settlement.Internal);
        orders[0] = OloOps.sub(T, 2 * LOT);
        uint256[3] memory replaced = OloOps.batchW(OloOps.REPLACE, false, 3, 0, 1, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, replaced[0]), [replaced[1], replaced[2]], Settlement.Internal);
        _logGas("broker_batch_replace_from_book");
    }

    /// A delegate's first relayed bulk: its nonce written for the first time.
    function test_relay_bulk_one_place() public {
        uint256 pk = 0xBEEF;
        vm.prank(account);
        broker.addDelegate(vm.addr(pk), true, Acts.ALL, uint64(block.timestamp + 3 days));
        _relayPlace(broker, pk, 1, 0, 790);
        _logGas("broker_relay_bulk_one_place");
    }

    /// The same delegate's second relayed bulk: its nonce already written.
    function test_relay_bulk_again() public {
        uint256 pk = 0xBEEF;
        vm.prank(account);
        broker.addDelegate(vm.addr(pk), true, Acts.ALL, uint64(block.timestamp + 3 days));
        _relayPlace(broker, pk, 1, 0, 790);
        _relayPlace(broker, pk, 1, 1, 791);
        _logGas("broker_relay_bulk_again");
    }

    /// A delegate's relayed bulk of 8 places, and of 64 (the most a bulk holds): the digest hashes every op.
    function test_relay_bulk_eight() public {
        _relayMany(8, "broker_relay_bulk_eight");
    }

    function test_relay_bulk_sixty_four() public {
        _relayMany(64, "broker_relay_bulk_sixty_four");
    }

    function _relayMany(uint256 n, string memory key) internal {
        uint256 pk = 0xBEEF;
        vm.prank(account);
        broker.addDelegate(vm.addr(pk), true, Acts.ALL, uint64(block.timestamp + 3 days));
        Op[] memory ops = new Op[](n);
        for (uint256 i; i < n; ++i) {
            ops[i] = Op(
                OpKind.Place,
                MarketWord.unwrap(OloOps.key(c)),
                OloOps.placeW(true, T, LOT, uint32(790 + i), SettleFlags.AUTO),
                0,
                0,
                ""
            );
        }
        bytes32 digest = BrokerSig.digest(broker, Settlement.Internal, ops, 1, 0, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        vm.prank(address(0xCAFE));
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), 1, type(uint64).max, 0, abi.encodePacked(r, s, v));
        _logGas(key);
    }

    /// An owner's first relayed bulk (generation 0), on a clone of its own with no delegate.
    function test_relay_bulk_owner() public {
        uint256 pk = 0xB0B;
        Broker owned = _signingOwnersClone(pk);
        _relayPlace(owned, pk, 0, 0, 790);
        _logGas("broker_relay_bulk_owner");
    }

    /// The owner's second relayed bulk.
    function test_relay_bulk_owner_again() public {
        uint256 pk = 0xB0B;
        Broker owned = _signingOwnersClone(pk);
        _relayPlace(owned, pk, 0, 0, 790);
        _relayPlace(owned, pk, 0, 1, 791);
        _logGas("broker_relay_bulk_owner_again");
    }

    /// A delegate's place that pulls from the owner's wallet: the owner's allowance is the only bound.
    function test_delegate_pull() public {
        vm.prank(account);
        broker.addDelegate(address(0xD1), true, Acts.ALL, uint64(block.timestamp + 10 days));
        vm.prank(address(0xD1));
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 790, SettleFlags.AUTO));
        _logGas("broker_delegate_pull");
    }

    /// `pk`'s bulk of one bid at `pos`, its escrow pulled from the owner's wallet, relayed by a stranger.
    function _relayPlace(Broker b, uint256 pk, uint64 generation, uint256 nonce, uint32 pos) internal {
        Op[] memory ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO), 0, 0, ""
        );
        bytes32 digest = BrokerSig.digest(b, Settlement.Internal, ops, generation, nonce, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        vm.prank(address(0xCAFE));
        b.relayBulk(Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, abi.encodePacked(r, s, v));
    }

    /// A clone owned by `pk`'s address, its quote funded and approved as the suite's clone's is.
    function _signingOwnersClone(uint256 pk) internal returns (Broker owned) {
        address owner = vm.addr(pk);
        owned = Broker(factory.create(owner));
        quote.mint(owner, 1e30);
        vm.prank(owner);
        quote.approve(address(owned), type(uint256).max);
    }

    // ------------------------------------------------- the same operations on OloBook, without the Broker

    /// `broker_place_shortfall` and a bulk's or a relayed bulk's place: the escrow from the wallet.
    function test_book_place_wallet() public {
        address who = _walletTrader(1);
        vm.prank(who);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 760, SettleFlags.WALLET));
        _logGas("book_place_wallet");
    }

    /// `broker_take_shortfall`: a wallet-mode take.
    function test_book_take_wallet() public {
        address maker = _plain(T, false, 2 * LOT);
        address who = _walletTrader(2);
        vm.prank(who);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
        _logGas("book_take_wallet");
    }

    /// `broker_take_from_book`: an account-mode take, the wallet's quote deposited first.
    function test_book_take() public {
        address maker = _plain(T, false, 2 * LOT);
        address who = _walletTrader(7);
        vm.prank(who);
        book.deposit(address(quote), 2 * _qu(LOT, T));
        vm.prank(who);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, 0))
        );
        _logGas("book_take");
    }

    /// `broker_take_then_rest_from_book`: an account-mode takeThenRest, the wallet's quote deposited first.
    function test_book_take_then_rest() public {
        address maker = _plain(T, false, LOT);
        address who = _walletTrader(8);
        vm.prank(who);
        book.deposit(address(quote), 3 * _qu(LOT, T));
        vm.prank(who);
        book.takeThenRest(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T)),
            OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, 0, 767))
        );
        _logGas("book_take_then_rest");
    }

    /// `broker_take_quote_mode`: a wallet-mode take in quote mode.
    function test_book_take_quote_wallet() public {
        address maker = _plain(T, false, 2 * LOT);
        address who = _walletTrader(3);
        vm.prank(who);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T)),
            OloOps.tagW(c, OloOps.quoteW(true, _qu(LOT, T) + 1_000, OloOps.WALLET))
        );
        _logGas("book_take_quote_wallet");
    }

    /// `broker_take_then_rest_shortfall`: a wallet-mode takeThenRest.
    function test_book_take_then_rest_wallet() public {
        address maker = _plain(T, false, LOT);
        address who = _walletTrader(4);
        vm.prank(who);
        book.takeThenRest(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[maker], T)),
            OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, OloOps.WALLET, 761))
        );
        _logGas("book_take_then_rest_wallet");
    }

    /// `broker_modify_increase`: the increase from the wallet.
    function test_book_modify_increase_wallet() public {
        address who = _walletTrader(5);
        vm.prank(who);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 762, SettleFlags.WALLET));
        vm.prank(who);
        book.modify(OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(762, T, 2 * LOT, SettleFlags.WALLET)));
        _logGas("book_modify_increase_wallet");
    }

    /// `broker_claim_internal`: the proceeds stay in the account.
    function test_book_claim() public {
        _bookClaim(763, 0, "book_claim");
    }

    /// `broker_claim_owner_wallet`: the proceeds to the wallet.
    function test_book_claim_wallet() public {
        _bookClaim(764, SettleFlags.WALLET, "book_claim_wallet");
    }

    /// `broker_cancel_internal`: the release stays in the account.
    function test_book_cancel() public {
        _bookCancel(765, 0, "book_cancel");
    }

    /// `broker_cancel_owner_wallet`: the release to the wallet.
    function test_book_cancel_wallet() public {
        _bookCancel(766, SettleFlags.WALLET, "book_cancel_wallet");
    }

    /// `broker_batch_post_from_book`: a batch post from the account.
    function test_book_batch_post() public {
        address maker = _maker();
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, 1, 0, 0, orders);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        _logGas("book_batch_post");
    }

    /// `broker_batch_cancel_owner_wallet`: a maker's own batch cancel, the release to its wallet (WALLET).
    function test_book_batch_cancel_wallet() public {
        address maker = _maker();
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 2, 0, 0, orders);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), post[0], [post[1], post[2]]);
        uint256[3] memory cancel = OloOps.maskW(OloOps.CANCEL, 2, SettleFlags.WALLET, 1);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), OloOps.tagW(c, cancel[0]), [cancel[1], cancel[2]]);
        _logGas("book_batch_cancel_wallet");
    }

    /// `broker_batch_claim_owner_wallet`: a maker's own batch claim, the proceeds to its wallet (WALLET).
    function test_book_batch_claim_wallet() public {
        address maker = _postAndFillSlot(false, 4);
        uint256[3] memory claim = OloOps.maskW(OloOps.CLAIM, 4, SettleFlags.WALLET, 0);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), OloOps.tagW(c, claim[0]), [claim[1], claim[2]]);
        _logGas("book_batch_claim_wallet");
    }

    /// `broker_deposit_topup`.
    function test_book_deposit() public {
        address who = _walletTrader(6);
        vm.prank(who);
        book.deposit(address(quote), _qu(LOT, T));
        _logGas("book_deposit");
    }

    /// `broker_withdraw_to_owner`.
    function test_book_withdraw() public {
        address maker = _maker();
        vm.prank(maker);
        book.withdraw(address(quote), _qu(LOT, T));
        _logGas("book_withdraw");
    }

    /// A wallet with both tokens approved to the book and nothing in its accounts.
    function _walletTrader(uint160 n) internal returns (address who) {
        who = address(0x30000 + n);
        base.mint(who, 1e30);
        quote.mint(who, 1e30);
        vm.startPrank(who);
        base.approve(address(book), type(uint256).max);
        quote.approve(address(book), type(uint256).max);
        vm.stopPrank();
    }

    function _bookClaim(uint32 pos, uint8 flags, string memory key) internal {
        address maker = _maker();
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, pos, 0));
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(pos, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
        vm.prank(maker);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, flags)));
        _logGas(key);
    }

    function _bookCancel(uint32 pos, uint8 flags, string memory key) internal {
        address maker = _maker();
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, pos, 0));
        vm.prank(maker);
        book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, flags)));
        _logGas(key);
    }

    function _createWith(bool flip, bool delegate, uint256 value, string memory key) internal {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        uint64 expiry = uint64(block.timestamp + 30 days);
        FlipPolicy memory policy = FlipPolicy({enabled: true, minEligibleFilled: 0});
        ModuleSetup[] memory modules = new ModuleSetup[](flip ? 1 : 0);
        if (flip) {
            modules[0] = ModuleSetup({
                factory: address(flips),
                init: abi.encode(policy),
                value: value,
                expiry: expiry,
                allMarkets: true,
                actions: 0
            });
        }
        DelegateInit[] memory delegates = new DelegateInit[](delegate ? 1 : 0);
        if (delegate) {
            delegates[0] = DelegateInit({who: address(0xD1), expiry: expiry, allMarkets: true, actions: 0});
        }
        if (value != 0) vm.deal(account, value);
        vm.prank(account);
        if (value != 0) factory.createWith{value: value}(delegates, modules);
        else factory.createWith(delegates, modules);
        _logGas(key);
    }

    function _delegatePlace(uint256 n, uint32 pos, string memory key) internal {
        address trader = address(0xD1);
        vm.startPrank(account);
        for (uint256 i; i < n; ++i) {
            address who = i + 1 == n ? trader : address(uint160(0xE000 + i));
            broker.addDelegate(who, true, Acts.ALL, uint64(1 + 10 days));
        }
        broker.depositToBook(address(quote), _qu(LOT, T));
        vm.stopPrank();
        vm.prank(trader);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, pos, 0));
        _logGas(key);
    }

    /// One ask of LOT at T in slot `slot` posted from the account (the clone's, else a new maker's), then bought whole by
    /// the taker from its wallet. Returns the slot's owner.
    function _postAndFillSlot(bool byBroker, uint16 slot) internal returns (address owner) {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, slot, 0, 0, orders);
        if (byBroker) {
            owner = address(broker);
            vm.startPrank(account);
            broker.depositToBook(address(base), LOT);
            broker.manageBatch(OloOps.key(c), post[0], [post[1], post[2]], Settlement.Internal);
            vm.stopPrank();
        } else {
            owner = _maker();
            vm.prank(owner);
            book.manageBatchSubs(OloOps.key(c), post[0], [post[1], post[2]]);
        }
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroupAt(owner, slot, 0x1, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
    }

    function _filled(uint32 pos) internal {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, pos, SettleFlags.AUTO));
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(pos, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
    }
}

/// FlipStrategy's rows (`forge test --isolate --match-contract GasBenchFlipStrategy -vv`): a strategy for a clone, its
/// policy, pairs hosted, and a pair's filled ask flipped into its other leg, empty or resting. A contract of their own,
/// apart from GasBenchBrokerHosting's rows.
contract GasBenchFlipStrategy is BrokerFixture {
    function test_flip_clone_init() public {
        FlipStrategyFactory created = _newFlipFactory(address(book), address(factory));
        vm.prank(account);
        created.create(address(broker));
        _logGas("per_user_flip_clone_init");
    }

    function test_flip_set_policy() public {
        FlipStrategyFactory created = _newFlipFactory(address(book), address(factory));
        vm.prank(account);
        FlipStrategy strategy = FlipStrategy(created.create(address(broker)));
        FlipPolicy memory policy = FlipPolicy({enabled: true, minEligibleFilled: 0});
        vm.prank(account);
        strategy.setPolicy(policy);
        _logGas("flip_set_policy");
    }

    /// A pair's filled ask flipped into its empty bid leg: the claim, then the bid placed in its never-written position.
    function test_flip() public {
        _flipFirst(false, "flip_claim_and_rest");
    }

    /// A pair's filled ask flipped into its resting bid leg: the claim, then the leg grown (the book's modify).
    function test_flip_into_live_leg() public {
        _flipFirst(true, "flip_claim_and_grow_leg");
    }

    /// One pair hosted, both legs placed in never-written positions from the book account, and linked.
    function test_flip_host_pair() public {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(c, _pairBytes(0, true), 0);
        _logGas("flip_host_pair");
    }

    /// An operator's rows: the UI's key, a delegate of the clone seated with the strategy's four actions on every market
    /// (or this one alone), hosts one pair, and cancels three, as the owner's rows do; with AUTO, the clone's account
    /// empty, the pair's escrow pulled from the owner's wallet within its allowance to the clone. Each over the owner's
    /// row: the key's seat read on the clone (and its market allowance), the clone's pause and the strategy's own seat.
    function test_flip_operator_host_and_cancel() public {
        FlipStrategy strategy = _strategy();
        address key = address(0x0E0A);
        vm.prank(account);
        broker.addDelegate(
            key, true, Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM, uint64(block.timestamp + 1 days)
        );
        vm.prank(key);
        strategy.hostPairs(c, _pairBytes(0, true), 0);
        _logGas("flip_operator_host_pair");
        vm.prank(key);
        strategy.hostPairs(c, bytes.concat(_pairBytes(2, true), _pairBytes(3, true), _pairBytes(4, true)), 0);
        uint32[] memory ids = new uint32[](3);
        (ids[0], ids[1], ids[2]) = (1, 2, 3);
        vm.prank(key);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        _logGas("flip_operator_cancel_three_pairs");
    }

    function test_flip_operator_host_pair_allowlisted() public {
        FlipStrategy strategy = _strategy();
        address key = address(0x0E0A);
        vm.startPrank(account);
        broker.addDelegate(
            key, false, Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM, uint64(block.timestamp + 1 days)
        );
        broker.allowMarket(key, uint32(m), true);
        vm.stopPrank();
        vm.prank(key);
        strategy.hostPairs(c, _pairBytes(0, true), 0);
        _logGas("flip_operator_host_pair_allowlisted");
    }

    function test_flip_operator_host_pair_auto() public {
        FlipStrategy strategy = _strategy(false);
        address key = address(0x0E0A);
        vm.startPrank(account);
        broker.addDelegate(
            key, true, Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM, uint64(block.timestamp + 1 days)
        );
        vm.stopPrank();
        vm.prank(key);
        strategy.hostPairs(c, _pairBytes(0, true), uint8(SettleFlags.AUTO));
        _logGas("flip_operator_host_pair_auto");
    }

    /// The owner's row of the same: its AUTO, the pair's escrow pulled from its wallet.
    function test_flip_host_pair_auto() public {
        FlipStrategy strategy = _strategy(false);
        vm.startPrank(account);
        strategy.hostPairs(c, _pairBytes(0, true), uint8(SettleFlags.AUTO));
        vm.stopPrank();
        _logGas("flip_host_pair_auto");
    }

    /// Ten pairs hosted in one call.
    function test_flip_host_ten_pairs() public {
        FlipStrategy strategy = _strategy();
        bytes memory pairs;
        for (uint32 i; i < 10; ++i) {
            pairs = bytes.concat(pairs, _pairBytes(i, true));
        }
        vm.prank(account);
        strategy.hostPairs(c, pairs, 0);
        _logGas("flip_host_ten_pairs");
    }

    /// Two pairs, and three, hosted and cancelled in one call each: two go one leg at a time, three are the fewest a
    /// stream carries (FlipStrategy.STREAM_MIN_PAIRS: two streamed cost about 1.2k more hosted, 0.1k cancelled).
    function test_flip_host_and_cancel_two_and_three_pairs() public {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(c, bytes.concat(_pairBytes(0, true), _pairBytes(1, true)), 0);
        _logGas("flip_host_two_pairs");
        vm.prank(account);
        strategy.hostPairs(c, bytes.concat(_pairBytes(2, true), _pairBytes(3, true), _pairBytes(4, true)), 0);
        _logGas("flip_host_three_pairs");
        uint32[] memory ids = new uint32[](2);
        ids[1] = 1;
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        _logGas("flip_cancel_two_pairs");
        ids = new uint32[](3);
        (ids[0], ids[1], ids[2]) = (2, 3, 4);
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        _logGas("flip_cancel_three_pairs");
    }

    /// Ten pairs hosted in one call with AUTO, the clone's account empty: every leg's escrow from the owner's wallet.
    function test_flip_host_ten_pairs_auto() public {
        FlipStrategy strategy = _strategy(false);
        bytes memory pairs;
        for (uint32 i; i < 10; ++i) {
            pairs = bytes.concat(pairs, _pairBytes(i, true));
        }
        vm.prank(account);
        strategy.hostPairs(c, pairs, 0x04);
        _logGas("flip_host_ten_pairs_auto");
    }

    /// Ten two-sided pairs cancelled in one call, every leg to the account.
    function test_flip_cancel_ten_pairs() public {
        FlipStrategy strategy = _strategy();
        bytes memory pairs;
        for (uint32 i; i < 10; ++i) {
            pairs = bytes.concat(pairs, _pairBytes(i, true));
        }
        vm.prank(account);
        strategy.hostPairs(c, pairs, 0);
        uint32[] memory ids = new uint32[](10);
        for (uint32 i; i < 10; ++i) {
            ids[i] = i;
        }
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        _logGas("flip_cancel_ten_pairs");
    }

    /// One two-sided pair cancelled, both legs to the account.
    function test_flip_cancel_pair() public {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(c, _pairBytes(0, true), 0);
        uint32[] memory ids = new uint32[](1);
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        _logGas("flip_cancel_pair");
    }

    /// A pair's filled ask, its empty bid leg moved by the owner to a never-written position and rested there in the same
    /// call (the relocation, then the flip).
    function test_flip_relocate_pair() public {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(c, _pairBytes(0, false), 0);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(707, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
        vm.prank(account);
        strategy.relocatePair(c, 0, 900, 707, 0);
        _logGas("flip_relocate_pair");
    }

    /// The steady state: a pair's legs side by side (708, 709), a full cycle flipped, then the ask's fill flipped into the
    /// bid leg rested again in its own position, the strategy's record of it already written.
    function test_flip_second_cycle() public {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(
            c, abi.encodePacked(uint32(708), uint32(T - 1000), uint112(LOT), uint32(709), uint32(T), uint112(LOT)), 0
        );
        _take(709, T, true, LOT);
        vm.prank(address(0xFEE));
        strategy.flip(c, 0, 0, 0);
        _take(708, T - 1000, false, type(uint112).max);
        vm.prank(address(0xFEE));
        strategy.flip(c, 0, 0, 0);
        _take(709, T, true, LOT);
        vm.prank(address(0xFEE));
        strategy.flip(c, 0, 0, 0);
        _logGas("flip_second_cycle_into_empty_leg");
    }

    function _take(uint32 pos, uint256 tick, bool buy, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(pos, tick)),
            OloOps.tagW(c, OloOps.takeW(buy, amount, OloOps.WALLET))
        );
    }

    /// A strategy for the clone, seated (place, amend, cancel, claim) and enabled, the account funded.
    function _strategy() internal returns (FlipStrategy strategy) {
        return _strategy(true);
    }

    /// The same, the clone's account funded or left empty.
    function _strategy(bool funded) internal returns (FlipStrategy strategy) {
        FlipStrategyFactory created = _newFlipFactory(address(book), address(factory));
        vm.prank(account);
        strategy = FlipStrategy(created.create(address(broker)));
        vm.startPrank(account);
        broker.addDelegate(
            address(strategy),
            true,
            Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM,
            uint64(block.timestamp + 30 days)
        );
        if (funded) {
            broker.depositToBook(address(base), 10 * LOT);
            broker.depositToBook(address(quote), 10 * LOT);
        }
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: 0}));
        vm.stopPrank();
    }

    /// Pair `i`: an ask of LOT at T in 707 + i and a bid at T - 1000 in 807 + i, of LOT when `live`, else reserved.
    function _pairBytes(uint32 i, bool live) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint32(807 + i), uint32(T - 1000), uint112(live ? LOT : 0), uint32(707 + i), uint32(T), uint112(LOT)
        );
    }

    function _flipFirst(bool live, string memory key) internal {
        FlipStrategy strategy = _strategy();
        vm.prank(account);
        strategy.hostPairs(c, _pairBytes(0, live), 0);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(707, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
        vm.prank(address(0xFEE));
        strategy.flip(c, 0, 0, 0);
        _logGas(key);
    }
}
