// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {FlipPolicy} from "../../src/hosting/IFlipStrategy.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {Acts, Op, Ops, Streams} from "./BrokerTestLib.sol";

/// Frame gas in a running market, `forge test --isolate --match-contract GasBenchBrokerSteadyState -vv`: the core's
/// GasBenchOlo conditions (the taker's accounts funded, one fill taken and claimed, positions warmed by `warmPool`),
/// and a Broker that keeps a working balance in its book account, so no row pulls from the owner's wallet. Each
/// `broker_steady_` row has a `book_steady_` row: the same operation by a maker of its own on OloBook, from its account.
/// GasBenchBrokerHosting measures the first-use paths (never-written positions, pulls from the wallet).
contract GasBenchBrokerSteadyState is BrokerFixture {
    /// The first of the positions `warmPool` writes in setUp.
    uint32 internal constant WARM = 5000;
    /// The direct rows' maker: funded accounts, as the Broker's.
    address internal maker;

    function setUp() public override {
        super.setUp();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        address w = _plain(T + 1, false, LOT);
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(w)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
        vm.prank(w);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(posOf[w], 0)));
        book.warmPool(m, WARM, 64);
        vm.startPrank(account);
        broker.depositToBook(address(base), 100 * LOT);
        broker.depositToBook(address(quote), 100 * LOT);
        vm.stopPrank();
        maker = _maker();
    }

    // ---------------------------------------------------------------- place

    function test_place() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, WARM + 1, 0));
        _logGas("broker_steady_place");
    }

    function test_book_place() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, WARM + 2, 0));
        _logGas("book_steady_place");
    }

    function test_book_place_ask() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T + 2, LOT, WARM + 3, 0));
        _logGas("book_steady_place_ask");
    }

    function test_bulk_two_places() public {
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, WARM + 4, 0), 0, 0, "");
        ops[1] =
            Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(false, T + 2, LOT, WARM + 5, 0), 0, 0, "");
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_bulk_two_places");
    }

    /// The same two places as one Stream operation: one book multicall, one settlement.
    function test_stream_two_places() public {
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(
            false,
            bytes.concat(
                OloOps.header(c),
                OloOps.place(0, T, true, LOT, WARM + 40),
                OloOps.place(0, T + 2, false, LOT, WARM + 41)
            )
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_stream_two_places");
    }

    /// Eight places from the account: eight operations of a bulk, or one Stream operation of eight PLACE ops.
    function test_bulk_eight_places() public {
        Op[] memory ops = new Op[](8);
        for (uint256 i; i < 8; ++i) {
            ops[i] = Op(
                OpKind.Place,
                MarketWord.unwrap(OloOps.key(c)),
                OloOps.placeW(i % 2 == 0, i % 2 == 0 ? T - i : T + 2 + i, LOT, WARM + 50 + uint32(i), 0),
                0,
                0,
                ""
            );
        }
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_bulk_eight_places");
    }

    function test_stream_eight_places() public {
        bytes memory data = OloOps.header(c);
        for (uint256 i; i < 8; ++i) {
            data = bytes.concat(
                data, OloOps.place(0, i % 2 == 0 ? T - i : T + 2 + i, i % 2 == 0, LOT, WARM + 50 + uint32(i))
            );
        }
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(false, data);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_stream_eight_places");
    }

    /// A filled ask claimed and an ask bought, as two operations of a bulk: the claim, then the take.
    function test_bulk_claim_then_take() public {
        address ask = _claimThenTakeSetup(WARM + 42);
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(WARM + 42, 0)), 0, 0, "");
        ops[1] = Op(
            OpKind.Take,
            MarketWord.unwrap(OloOps.key(c)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, 0)),
            0,
            0,
            OloOps.poolList(OloOps.poolEntry(posOf[ask], T))
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_bulk_claim_then_take");
    }

    /// The same as one Stream operation: the TAKE first (the book's order), the CLAIM after it paying for it.
    function test_stream_claim_then_take() public {
        address ask = _claimThenTakeSetup(WARM + 43);
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(
            false,
            bytes.concat(
                OloOps.header(c),
                OloOps.takeOp(0, true, 0, LOT, 0, OloOps.poolList(OloOps.poolEntry(posOf[ask], T))),
                OloOps.claim(0, WARM + 43)
            )
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_stream_claim_then_take");
    }

    /// Four filled asks claimed and an ask bought: five operations of a bulk, or one Stream operation.
    function test_bulk_claim_four_then_take() public {
        address ask = _claimFourSetup();
        Op[] memory ops = new Op[](5);
        for (uint256 i; i < 4; ++i) {
            ops[i] = Op(
                OpKind.Claim,
                MarketWord.unwrap(OloOps.key(c)),
                OloOps.tagW(c, OloOps.posW(WARM + 44 + uint32(i), 0)),
                0,
                0,
                ""
            );
        }
        ops[4] = Op(
            OpKind.Take,
            MarketWord.unwrap(OloOps.key(c)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, 0)),
            0,
            0,
            OloOps.poolList(OloOps.poolEntry(posOf[ask], T))
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_bulk_claim_four_then_take");
    }

    function test_stream_claim_four_then_take() public {
        address ask = _claimFourSetup();
        bytes memory data = bytes.concat(
            OloOps.header(c), OloOps.takeOp(0, true, 0, LOT, 0, OloOps.poolList(OloOps.poolEntry(posOf[ask], T)))
        );
        for (uint256 i; i < 4; ++i) {
            data = bytes.concat(data, OloOps.claim(0, WARM + 44 + uint32(i)));
        }
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(false, data);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _logGas("broker_steady_stream_claim_four_then_take");
    }

    function _claimFourSetup() internal returns (address ask) {
        for (uint32 i; i < 4; ++i) {
            vm.prank(account);
            broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 44 + i, 0));
            _fill(WARM + 44 + i);
        }
        ask = _plain(T, false, LOT);
    }

    /// The clone's ask at `pos` filled, and another maker's ask of LOT at T to buy.
    function _claimThenTakeSetup(uint32 pos) internal returns (address ask) {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, pos, 0));
        _fill(pos);
        ask = _plain(T, false, LOT);
    }

    // ----------------------------------------------------------------- take

    function test_take() public {
        address ask = _plain(T, false, 2 * LOT);
        vm.prank(account);
        broker.take(
            OloOps.key(c), OloOps.poolList(OloOps.poolEntry(posOf[ask], T)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0))
        );
        _logGas("broker_steady_take");
    }

    function test_book_take() public {
        address ask = _plain(T, false, 2 * LOT);
        vm.prank(maker);
        book.take(
            OloOps.key(c), OloOps.poolList(OloOps.poolEntry(posOf[ask], T)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0))
        );
        _logGas("book_steady_take");
    }

    function test_take_then_rest() public {
        address ask = _plain(T, false, LOT);
        vm.prank(account);
        broker.takeThenRest(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[ask], T)),
            OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, 0, WARM + 6))
        );
        _logGas("broker_steady_take_then_rest");
    }

    function test_book_take_then_rest() public {
        address ask = _plain(T, false, LOT);
        vm.prank(maker);
        book.takeThenRest(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(posOf[ask], T)),
            OloOps.tagW(c, OloOps.restW(true, 2 * LOT, T, 0, WARM + 7))
        );
        _logGas("book_steady_take_then_rest");
    }

    // ------------------------------------------------- modify, claim, cancel

    function test_modify() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, WARM + 8, 0));
        vm.prank(account);
        broker.amend(OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(WARM + 8, T, 2 * LOT, 0)));
        _logGas("broker_steady_modify");
    }

    function test_book_modify() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, WARM + 9, 0));
        vm.prank(maker);
        book.modify(OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(WARM + 9, T, 2 * LOT, 0)));
        _logGas("book_steady_modify");
    }

    function test_claim() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 10, 0));
        _fill(WARM + 10);
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 10, 0)), Settlement.Internal);
        _logGas("broker_steady_claim");
    }

    function test_book_claim() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 11, 0));
        _fill(WARM + 11);
        vm.prank(maker);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 11, 0)));
        _logGas("book_steady_claim");
    }

    function test_cancel() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 12, 0));
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 12, 0)), Settlement.Internal);
        _logGas("broker_steady_cancel");
    }

    function test_book_cancel() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 13, 0));
        vm.prank(maker);
        book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 13, 0)));
        _logGas("book_steady_cancel");
    }

    /// A release paid to the owner's wallet (OwnerWallet), the clone's accounts already holding both tokens.
    function test_claim_owner_wallet() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 30, 0));
        _fill(WARM + 30);
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 30, 0)), Settlement.OwnerWallet);
        _logGas("broker_steady_claim_owner_wallet");
    }

    /// The maker's own claim paid to its wallet (WALLET).
    function test_book_claim_wallet() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 31, 0));
        _fill(WARM + 31);
        vm.prank(maker);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 31, 0x02)));
        _logGas("book_steady_claim_wallet");
    }

    function test_cancel_owner_wallet() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 32, 0));
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 32, 0)), Settlement.OwnerWallet);
        _logGas("broker_steady_cancel_owner_wallet");
    }

    function test_book_cancel_wallet() public {
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 33, 0));
        vm.prank(maker);
        book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 33, 0x02)));
        _logGas("book_steady_cancel_wallet");
    }

    // ------------------------------------------------------------- a batch

    /// A requote: one sub-order of a used slot replaced at another tick.
    function test_batch_replace() public {
        uint256[3] memory post = _batch(OloOps.POST, 0, T, false);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), post[0], [post[1], post[2]], Settlement.Internal);
        uint256[3] memory again = _batch(OloOps.REPLACE, 1, T + 1, true);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), again[0], [again[1], again[2]], Settlement.Internal);
        _logGas("broker_steady_batch_replace");
    }

    function test_book_batch_replace() public {
        uint256[3] memory post = _batch(OloOps.POST, 0, T, false);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), post[0], [post[1], post[2]]);
        uint256[3] memory again = _batch(OloOps.REPLACE, 1, T + 1, true);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), again[0], [again[1], again[2]]);
        _logGas("book_steady_batch_replace");
    }

    // ---------------------------------------------------- a batch release

    /// A batch cancel of one live ask (slot 2), its release kept in the clone's account (Internal).
    function test_batch_cancel() public {
        _postAsk(true, 2);
        uint256[3] memory w = _release(OloOps.CANCEL, 2, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        _logGas("broker_steady_batch_cancel");
    }

    /// The same batch cancel, its release paid to the owner's wallet (OwnerWallet).
    function test_batch_cancel_owner_wallet() public {
        _postAsk(true, 2);
        uint256[3] memory w = _release(OloOps.CANCEL, 2, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.OwnerWallet);
        _logGas("broker_steady_batch_cancel_owner_wallet");
    }

    /// A batch claim of one ask filled whole (slot 3), its proceeds kept in the clone's account (Internal).
    function test_batch_claim() public {
        _postAsk(true, 3);
        _fillSlot(address(broker), 3);
        uint256[3] memory w = _release(OloOps.CLAIM, 3, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        _logGas("broker_steady_batch_claim");
    }

    /// The same batch claim, its proceeds paid to the owner's wallet (OwnerWallet).
    function test_batch_claim_owner_wallet() public {
        _postAsk(true, 3);
        _fillSlot(address(broker), 3);
        uint256[3] memory w = _release(OloOps.CLAIM, 3, 0);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.OwnerWallet);
        _logGas("broker_steady_batch_claim_owner_wallet");
    }

    function test_book_batch_cancel() public {
        _postAsk(false, 2);
        uint256[3] memory w = _release(OloOps.CANCEL, 2, 0);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        _logGas("book_steady_batch_cancel");
    }

    /// The maker's own batch cancel paid to its wallet (WALLET).
    function test_book_batch_cancel_wallet() public {
        _postAsk(false, 2);
        uint256[3] memory w = _release(OloOps.CANCEL, 2, 0x02);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        _logGas("book_steady_batch_cancel_wallet");
    }

    function test_book_batch_claim() public {
        _postAsk(false, 3);
        _fillSlot(maker, 3);
        uint256[3] memory w = _release(OloOps.CLAIM, 3, 0);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        _logGas("book_steady_batch_claim");
    }

    /// The maker's own batch claim paid to its wallet (WALLET).
    function test_book_batch_claim_wallet() public {
        _postAsk(false, 3);
        _fillSlot(maker, 3);
        uint256[3] memory w = _release(OloOps.CLAIM, 3, 0x02);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        _logGas("book_steady_batch_claim_wallet");
    }

    // ----------------------------------------------------------------- flip

    /// A pair's filled ask flipped, anyone's call: the claim, then its empty bid leg placed in a warm position, from the
    /// clone's book account alone.
    function test_flip() public {
        _flip(false, true, "broker_steady_flip");
    }

    /// The same flip into the pair's resting bid leg: the claim, then the leg grown (the book's modify).
    function test_flip_into_live_leg() public {
        _flip(true, true, "broker_steady_flip_into_live_leg");
    }

    /// The flip with the strategy seated for this market alone (its allowlist) rather than all markets: the clone
    /// reads the market's permission too.
    function test_flip_allowlist() public {
        _flip(false, false, "broker_steady_flip_allowlist");
    }

    /// The owner's own `claimToPlace` of a filled ask: the claim, then a bid in a warm position.
    function test_owner_claim_to_place() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, WARM + 14, 0));
        _fill(WARM + 14);
        vm.prank(account);
        broker.claimToPlace(
            OloOps.key(c), OloOps.tagW(c, OloOps.posW(WARM + 14, 0)), OloOps.placeW(true, T, LOT, WARM + 15, 0)
        );
        _logGas("broker_steady_owner_claim_to_place");
    }

    function _flip(bool live, bool allMarkets, string memory key) internal {
        FlipStrategyFactory created = _newFlipFactory(address(book), address(factory));
        vm.prank(account);
        FlipStrategy strategy = FlipStrategy(created.create(address(broker)));
        vm.startPrank(account);
        broker.addDelegate(
            address(strategy),
            allMarkets,
            Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM,
            uint64(block.timestamp + 30 days)
        );
        if (!allMarkets) broker.allowMarket(address(strategy), uint32(m), true);
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: 0}));
        // the pair: an ask of LOT at T in WARM + 14, its bid leg at T - 1000 in WARM + 15 (of LOT when `live`)
        strategy.hostPairs(
            c,
            abi.encodePacked(
                uint32(WARM + 15), uint32(T - 1000), uint112(live ? LOT : 0), uint32(WARM + 14), uint32(T), uint112(LOT)
            ),
            0
        );
        vm.stopPrank();
        _fill(WARM + 14);
        vm.prank(address(0xFEE));
        strategy.flip(c, 0, 0, 0);
        _logGas(key);
    }

    // -------------------------------------------------------------- helpers

    /// The taker fills the ask at `pos` whole, from its account.
    function _fill(uint32 pos) internal {
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(OloOps.poolEntry(pos, T)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
    }

    /// One ask of LOT at T in batch slot `slot`, from the account: the clone's (`byBroker`) or the direct maker's.
    function _postAsk(bool byBroker, uint16 slot) internal {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, slot, 0, 0, orders);
        if (byBroker) {
            vm.prank(account);
            broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        } else {
            vm.prank(maker);
            book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        }
    }

    /// The taker buys the ask in `owner`'s slot `slot` whole, from its account.
    function _fillSlot(address owner, uint16 slot) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroupAt(owner, slot, 0x1, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, 0))
        );
    }

    /// A batch cancel (sub-order 0) or claim of slot `slot`, in the version's tag, with settle `flags`.
    function _release(uint8 kind, uint16 slot, uint8 flags) internal view returns (uint256[3] memory w) {
        w = OloOps.maskW(kind, slot, flags, kind == OloOps.CANCEL ? 0x1 : 0);
        w[0] = OloOps.tagW(c, w[0]);
    }

    /// Slot 1's words for `kind`: one ask of LOT at `tick` (sub-order 0), the version's tag when `tagged`.
    function _batch(uint8 kind, uint8 mask, uint256 tick, bool tagged) internal view returns (uint256[3] memory w) {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(tick, LOT);
        w = OloOps.batchW(kind, false, 1, 0, mask, orders);
        if (tagged) w[0] = OloOps.tagW(c, w[0]);
    }
}
