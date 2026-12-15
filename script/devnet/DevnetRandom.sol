// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetRouter} from "./DevnetRouter.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IERC20Minimal} from "olobook/src/interfaces/IERC20Minimal.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {BatchView} from "olobook/test/BatchView.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The random phase: seeded valid operations by several actors on every market and version (rests, cancels,
/// claims, takes, router swaps, deposits and withdrawals, the owner's shares, floors and fees), skipping what would
/// revert, so a run is the same on a fresh anvil.
abstract contract DevnetRandom is DevnetRouter {
    /// One seeded operation on any market: a rest in its current version (a place, a stream's PLACE, a batch post,
    /// replace or modify, a takeThenRest's rest), a cancel or claim of an order of any version, a take of any
    /// version's orders (a third of them an older one's, OLO_INDEXING 1.1), a router swap, a deposit or withdrawal, or
    /// an admin op (`_rndAdmin`).
    function _randomOp(uint256 s) internal returns (bool) {
        uint256 kind = s % 100;
        uint256 maker = M1 + (s >> 8) % 4;
        uint32 mid = uint32(1 + (s >> 16) % nMarkets);
        if (kind < 20) return _rndPlace(s, maker, mid);
        if (kind < 30) return _rndOrderOp(s, maker, mid);
        if (kind < 38) return _rndMulticall(s, maker);
        if (kind < 48) {
            return _rndBatch(s, maker, [WBTC_USDC, USDT_USDC, BIG_USDC, WETH_USDC_4, WBTC_USDC_3][(s >> 16) % 5]);
        }
        if (kind < 82) return _rndTake(s, T1 + (s >> 8) % 3, mid);
        if (kind < 90) return _rndRouter(s);
        if (kind < 96) return _rndMoney(s, M1 + (s >> 8) % 7);
        return _rndAdmin(s, mid);
    }

    /// A version of market `mid` drawn by `s`: an older one a third of the time (when it has one), else the current.
    function _rndVersion(uint256 s, uint32 mid) internal view returns (MarketWord) {
        uint256 n = vers[mid].length;
        if (n == 1 || s % 3 != 0) return cfg[mid];
        return vers[mid][(s >> 2) % (n - 1)];
    }

    /// The owner's ops: the drawn market's share or its fee 100 ppm up or down (its next version, OLO_INDEXING 1.1;
    /// a fee's warming up to 4 positions of it), the global share, a pair's share or floor (set, or lifted one time in
    /// four; a pair of two tokens drawn, refused when they are one), the global floor (up to 60 ppm). Every fee and
    /// floor drawn is within one step (10,000 ppm) of the one it replaces.
    function _rndAdmin(uint256 s, uint32 mid) internal returns (bool ok) {
        uint256 admin = book.owner() == a[OWNER] ? OWNER : D;
        uint256 op = (s >> 24) % 6;
        address[N_TOKENS] memory tk = [address(weth), address(usdc), address(wbtc), address(usdt), address(big)];
        address x = tk[(s >> 28) % N_TOKENS];
        address y = tk[(s >> 32) % N_TOKENS];
        bool set = (s >> 36) % 4 != 0;
        uint256 v = s >> 40;
        bytes memory data;
        if (op == 0) {
            data = abi.encodeCall(IOloBookExt.setMarketMakerShare, (mid, uint48(v % 10_001)));
        } else if (op == 1) {
            data = abi.encodeCall(IOloBookExt.setGlobalMakerShare, (uint24(v % 10_001)));
        } else if (op == 2) {
            data = abi.encodeCall(IOloBookExt.setPairMakerShare, (x, y, set ? uint40(v % 10_001) : 0, set));
        } else if (op == 3) {
            data = abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (uint32(v % 61)));
        } else if (op == 4) {
            data = abi.encodeCall(IOloBookExt.setPairFeeFloor, (x, y, set ? uint32(v % 61) : 0, set));
        } else {
            uint256 fee = cfg[mid].feePpm();
            uint256 to = (v & 1 == 0 || fee < 100) && fee + 100 <= 1_000 ? fee + 100 : fee - 100;
            data = abi.encodeCall(IOloBookExt.setMarketFee, (mid, uint24(to), uint64((v >> 1) % 5)));
        }
        ok = _try(admin, address(book), 0, data);
        if (ok && (op == 0 || op == 5)) _versioned(mid);
    }

    /// The random phase leaves no fee floor in force (the harnesses list after it): the global floor back to 0 and
    /// every pair's floor among the devnet's tokens lifted, each only when set (every one within one step: the random
    /// floors are at most 60 ppm); it reverts when one is left.
    function _liftFloors() internal {
        uint256 admin = book.owner() == a[OWNER] ? OWNER : D;
        (, uint24 globalFloor,,,,) = book.pairDefaultsOf(address(0), address(1));
        if (globalFloor != 0) _try(admin, address(book), 0, abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (0)));
        (, globalFloor,,,,) = book.pairDefaultsOf(address(0), address(1));
        require(globalFloor == 0, "devnet: the global fee floor back to 0");
        address[N_TOKENS] memory tk = [address(weth), address(usdc), address(wbtc), address(usdt), address(big)];
        for (uint256 i; i < N_TOKENS; ++i) {
            for (uint256 j = i + 1; j < N_TOKENS; ++j) {
                (,, bool floorSet,,,) = book.pairDefaultsOf(tk[i], tk[j]);
                if (!floorSet) continue;
                _try(admin, address(book), 0, abi.encodeCall(IOloBookExt.setPairFeeFloor, (tk[i], tk[j], 0, false)));
                (,, floorSet,,,) = book.pairDefaultsOf(tk[i], tk[j]);
                require(!floorSet, "devnet: every pair's fee floor lifted");
            }
        }
    }

    /// A market's base token's middle tick (its quote a dollar).
    function _mid(uint32 mid) internal view returns (uint256) {
        address b = book.tokenAddr(cfg[mid].baseId());
        if (b == address(wbtc)) return B;
        if (b == address(usdt)) return U;
        if (b == address(big)) return G;
        return E;
    }

    /// The market's maker tick spacing (its middle is on it; a key field, the same in every version).
    function _spacing(uint32 mid) internal view returns (uint256) {
        return cfg[mid].spacing();
    }

    /// An amount on market `mid`, worth its minQuote at its ticks: WETH 0.004 to 5 (q 6 to 10), WBTC 2,000 sat to 30
    /// (q 0 to 2), USDT 1 wei to 5,000 (q 0, 1), BIG 1 wei to 1,000 tokens (q 0 to 19).
    function _rndAmount(uint256 s, uint32 mid) internal view returns (uint256) {
        address b = book.tokenAddr(cfg[mid].baseId());
        if (b == address(wbtc)) return 2_000 + s % 3e9;
        if (b == address(usdt)) return 1 + s % 5e9;
        if (b == address(big)) return 1 + (s >> 8) % (10 ** (s % 28));
        return 4e15 + s % 5e18;
    }

    /// A maker tick 1 to 150 spacings from the market's middle.
    function _rndTick(uint256 s, uint32 mid, bool bid) internal view returns (uint256) {
        uint256 off = (1 + s % 150) * _spacing(mid);
        return bid ? _mid(mid) - off : _mid(mid) + off;
    }

    /// A place under the market's key K: it rests in the current version.
    function _rndPlace(uint256 s, uint256 maker, uint32 mid) internal returns (bool) {
        bool bid = (s >> 24) & 1 == 1;
        uint32 pos = uint32(64 + (s >> 32) % 128);
        uint8 flags = uint8((((s >> 72) % 8) << 4) | [uint8(0), 0, SettleFlags.WALLET, SettleFlags.AUTO][(s >> 76) % 4]);
        uint256 p = OloOps.placeW(bid, _rndTick(s >> 40, mid, bid), _rndAmount(s >> 80, mid), pos, flags);
        return _try(maker, address(book), 0, abi.encodeCall(IOloBookCore.place, (OloOps.key(cfg[mid]), p)));
    }

    /// A cancel or claim of one of the maker's own orders in positions 64-191 of any version of the market (a claim:
    /// one with fills), by its version's tag, or a modify of one in the current version (an older one's is
    /// MarketFrozen).
    function _rndOrderOp(uint256 s, uint256 maker, uint32 mid) internal returns (bool) {
        uint8 flags =
            [uint8(0), SettleFlags.WALLET, SettleFlags.AUTO, SettleFlags.WALLET | SettleFlags.AUTO][(s >> 40) % 4];
        uint256 op = (s >> 44) % 3;
        (bool found, MarketWord c, uint32 pos, bool bid) = _rndMine(mid, maker, s >> 24, op == 1, op == 2);
        if (!found) return false;
        if (op == 0) return _try(maker, address(book), 0, _cancelData(c, OloOps.posW(pos, flags)));
        if (op == 1) return _try(maker, address(book), 0, _claimData(c, OloOps.posW(pos, flags)));
        uint256 p = OloOps.modifyW(pos, _rndTick(s >> 52, mid, bid), _rndAmount(s >> 64, mid), flags);
        return _try(maker, address(book), 0, _modifyData(c, p));
    }

    /// One of `maker`'s live orders in positions 64-191 of market `mid`, of any version (of the current one only, when
    /// asked), picked by `s` (with fills, if asked): its version's C, its position and its side.
    function _rndMine(uint32 mid, uint256 maker, uint256 s, bool withFills, bool currentOnly)
        internal
        view
        returns (bool found, MarketWord c, uint32 pos, bool bid)
    {
        uint256 nv = vers[mid].length;
        uint256 from = currentOnly ? nv - 1 : 0;
        uint256[] memory hits = new uint256[](128 * (nv - from));
        uint256 n;
        for (uint256 v = from; v < nv; ++v) {
            for (uint32 q = 64; q < 192; ++q) {
                (uint256 tick,, uint256 filled,, address owner) = book.orderOf(vers[mid][v], q);
                if (tick == 0 || owner != a[maker] || (withFills && filled == 0)) continue;
                hits[n++] = (v << 32) | q;
            }
        }
        if (n == 0) return (false, c, 0, false);
        uint256 h = hits[s % n];
        c = vers[mid][h >> 32];
        pos = uint32(h);
        (,,, bid,) = book.orderOf(c, pos);
        found = true;
    }

    /// One of `maker`'s live orders in positions 64-191 of the version `c` names, picked by `s` (with fills, if
    /// asked).
    function _rndMineAt(MarketWord c, uint256 maker, uint256 s, bool withFills)
        internal
        view
        returns (bool found, uint32 pos)
    {
        uint32[] memory hits = new uint32[](128);
        uint256 n;
        for (uint32 q = 64; q < 192; ++q) {
            (uint256 tick,, uint256 filled,, address owner) = book.orderOf(c, q);
            if (tick == 0 || owner != a[maker] || (withFills && filled == 0)) continue;
            hits[n++] = q;
        }
        if (n == 0) return (false, 0);
        return (true, hits[s % n]);
    }

    /// A stream over WETH/USDC (0) and WETH/USDC at 5 or 4 figures, BIG/USDC or USDT/USDC (1), each header word its
    /// market's key K or its current C (3.2: the same version), now and then WETH/USDC's an older version's C, under
    /// which the stream's ops of index 0 only cancel and claim (a PLACE or MODIFY there is MarketFrozen).
    function _rndMulticall(uint256 s, uint256 maker) internal returns (bool) {
        uint32 first = WETH_USDC;
        uint32 other = [WETH_USDC_5, WETH_USDC_4, BIG_USDC, USDT_USDC][(s >> 20) % 4];
        uint256 nv = vers[first].length;
        bool older = nv > 1 && (s >> 34) % 4 == 0;
        MarketWord c0 = older ? vers[first][(s >> 36) % (nv - 1)] : cfg[first];
        MarketWord w0 = !older && (s >> 35) & 1 == 0 ? OloOps.key(c0) : c0;
        MarketWord w1 = (s >> 44) & 1 == 0 ? OloOps.key(cfg[other]) : cfg[other];
        bytes memory data = _hdr(w0, w1);
        uint256 n = 2 + (s >> 24) % 4;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(s, i)));
            uint8 ci = uint8(r % 2);
            uint32 mid = ci == 0 ? first : other;
            bool bid = (r >> 8) & 1 == 1;
            uint32 pos = uint32(64 + (r >> 16) % 128);
            uint256 tick = _rndTick(r >> 24, mid, bid);
            uint256 amount = _rndAmount(r >> 40, mid);
            uint256 op = (r >> 72) % 8;
            if (ci == 0 && older && op <= 5) op = 3 + (r >> 80) % 2; // CANCEL or CLAIM
            bytes memory o;
            if (op <= 1) {
                o = OloOps.placeProbe(ci, tick, bid, amount, pos, uint8((r >> 80) % 8));
            } else if (op == 2) {
                o = OloOps.place(ci, tick, bid, amount, pos); // no probes: a busy position reverts the stream
            } else if (op >= 3 && op <= 5) {
                (bool found, uint32 own) = _rndMineAt(ci == 0 ? c0 : cfg[other], maker, r >> 88, op == 4);
                if (found) pos = own;
                if (op == 3) o = OloOps.cancel(ci, pos);
                else if (op == 4) o = OloOps.claim(ci, pos);
                else o = OloOps.modify(ci, pos, tick, amount);
            } else if (op == 6) {
                o = OloOps.deposit(usdcId, uint128(1 + (r >> 88) % 1e9));
            } else {
                o = OloOps.withdraw(wethId, uint128(1 + (r >> 88) % 1e15));
            }
            data = bytes.concat(data, o);
        }
        uint8 settle = [uint8(0), SettleFlags.WALLET, SettleFlags.AUTO][(s >> 32) % 3];
        return _try(maker, address(book), 0, _mcData(settle, data));
    }

    /// A batch operation on one of the maker's slots 100-102 of the market (ops the book would refuse are skipped): a
    /// post or a replace of 1-4 sub-orders of one side, a modify of some indices (a live one moved or resized, an empty
    /// one filled), in its current version; a cancel of some, or a claim, in a version the slot holds sub-orders in
    /// (`_rndSlotVersion`: an older one's too, by its tag); flags from the wallet or auto-funded.
    function _rndBatch(uint256 s, uint256 maker, uint32 mid) internal returns (bool) {
        uint16 slot = uint16(100 + (s >> 24) % 3);
        uint256 kind = (s >> 32) % 5;
        MarketWord c = kind >= OloOps.CANCEL ? _rndSlotVersion(mid, a[maker], slot, s >> 64) : cfg[mid];
        (uint256 w,) = book.batchOf(c, a[maker], slot);
        if (_liveOf(w) == 0 && (kind == OloOps.MODIFY || kind == OloOps.CANCEL)) {
            kind = OloOps.POST;
            c = cfg[mid];
            (w,) = book.batchOf(c, a[maker], slot);
        }
        uint8 flags =
            [uint8(0), SettleFlags.WALLET, SettleFlags.AUTO, SettleFlags.WALLET | SettleFlags.AUTO][(s >> 36) % 4];
        uint8 mask = uint8(1 + (s >> 40) % 15);
        uint256[3] memory p;
        if (kind <= OloOps.REPLACE) {
            bool bid = (s >> 44) & 1 == 1;
            uint256 sp = _spacing(mid);
            uint256 off = sp * (1 + (s >> 48) % 50);
            uint256 from = bid ? _mid(mid) - off : _mid(mid) + off;
            p = OloOps.ladderW(uint8(kind), bid, slot, flags, from, _rndAmount(s >> 56, mid), 1 + (s >> 80) % 4, sp);
        } else if (kind == OloOps.MODIFY) {
            uint256[4] memory o;
            for (uint256 i; i < 4; ++i) {
                if ((mask >> i) & 1 == 0) continue;
                uint256 r = uint256(keccak256(abi.encode(s, i)));
                uint256 tick = BatchView.tickOf(w, i);
                if (tick == 0 || r % 3 == 0) tick = _rndTick(r >> 8, mid, w & 1 == 1); // moved
                o[i] = OloOps.sub(tick, _rndAmount(r >> 32, mid));
            }
            p = OloOps.batchW(OloOps.MODIFY, false, slot, flags, mask, o);
        } else {
            p = OloOps.maskW(uint8(kind), slot, flags, kind == OloOps.CANCEL ? mask : 0);
        }
        return _try(maker, address(book), 0, OloOps.batchCalldata(IOloBookCore.manageBatchSubs.selector, c, p));
    }

    /// The version of market `mid` a cancel or claim of `maker`'s slot `slot` names: one drawn by `s` among those the
    /// slot holds sub-orders in (open or filled, unsettled), else the current one.
    function _rndSlotVersion(uint32 mid, address maker, uint16 slot, uint256 s) internal view returns (MarketWord) {
        uint256 nv = vers[mid].length;
        uint256[] memory hits = new uint256[](nv);
        uint256 n;
        for (uint256 v; v < nv; ++v) {
            (uint256 w,) = book.batchOf(vers[mid][v], maker, slot);
            if (_liveOf(w) != 0) hits[n++] = v;
        }
        return n == 0 ? cfg[mid] : vers[mid][hits[s % n]];
    }

    function _liveOf(uint256 w) internal pure returns (uint256 m) {
        for (uint256 i; i < 4; ++i) {
            if (BatchView.tickOf(w, i) != 0) m |= 1 << i;
        }
    }

    /// The take list of what rests in the version `c` names on the side a take consumes: positions 64-191 (kind 0) and
    /// the random phase's slots (kind 1), each naming its sub-orders with open units at their ticks; now and then a
    /// stale entry (one spacing better than the sub-order: skipped), an index left out, or a slot on the taker's own
    /// side (skipped whole).
    function _rndList(uint256 s, MarketWord c, bool buy) internal view returns (bytes memory list) {
        return _rndList(s, c, buy, 0);
    }

    /// `_rndList`, a takeThenRest's: its pool entries of orders within `limit` (its rest's tick) at the limit, the
    /// bound a list builder may put there (an order fills at its own tick while that is the entry's or better); the
    /// others at their own ticks (the limit bounds only the rest).
    function _rndList(uint256 s, MarketWord c, bool buy, uint256 limit) internal view returns (bytes memory list) {
        bytes memory ids;
        for (uint32 pos = 64; pos < 192; ++pos) {
            (uint256 tick, uint256 open,, bool bid,) = book.orderOf(c, pos);
            if (open == 0 || bid == buy) continue;
            bool within = limit != 0 && (buy ? tick <= limit : tick >= limit);
            ids = bytes.concat(ids, OloOps.poolEntry(pos, within ? limit : tick));
        }
        bytes memory groups;
        for (uint256 maker = M1; maker <= M4; ++maker) {
            for (uint16 slot = 100; slot < 103; ++slot) {
                (uint256 w,) = book.batchOf(c, a[maker], slot);
                uint256 r = uint256(keccak256(abi.encode(s, maker, slot)));
                if ((w & 1 == 1) == buy && r % 7 != 0) continue; // the taker's own side, now and then named
                uint8 mask;
                uint256[4] memory ticks;
                for (uint256 i; i < 4; ++i) {
                    (uint256 tick,, uint256 open) = BatchView.subOf(w, i);
                    if (open == 0 || (r >> (8 + i)) % 9 == 0) continue;
                    mask |= uint8(1 << i);
                    ticks[i] = tick;
                    if ((r >> (16 + i)) % 11 == 0) ticks[i] = buy ? tick - c.spacing() : tick + c.spacing(); // stale
                }
                if (mask != 0) groups = bytes.concat(groups, OloOps.slotGroup(a[maker], slot, mask, ticks));
            }
        }
        if (ids.length != 0) list = OloOps.poolList(ids);
        if (groups.length != 0) {
            bytes memory batches = OloOps.batchList(groups);
            list = (s >> 60) & 1 == 0 ? bytes.concat(list, batches) : bytes.concat(batches, list);
        }
    }

    /// A take over what rests in a version of the market (`_rndVersion`: a third of the time an older one's orders;
    /// `_rndList`), under K with that version's tag: base mode or quote mode, sometimes in wallet mode, fill-or-kill
    /// with a tolerance, or a takeThenRest (its fills in the version drawn, its rest in the current one).
    function _rndTake(uint256 s, uint256 taker, uint32 mid) internal returns (bool) {
        bool buy = (s >> 24) & 1 == 1;
        uint256 amount = _rndAmount(s >> 32, mid) * 2;
        uint8 mode = (s >> 48) % 4 == 0 ? OloOps.WALLET : 0;
        MarketWord c = _rndVersion(s >> 100, mid);
        if ((s >> 52) % 5 == 0) {
            uint256 limit = buy ? _mid(mid) + 200 * _spacing(mid) : _mid(mid) - 200 * _spacing(mid); // a maker tick
            uint256 pr = OloOps.restW(buy, amount, limit, mode | 0x70, uint32(64 + (s >> 56) % 128));
            bytes memory rl = _rndList(s, c, buy, limit);
            bytes memory rest = abi.encodeCall(IOloBookCore.takeThenRest, (OloOps.key(c), rl, OloOps.tagW(c, pr)));
            return _try(taker, address(book), 0, rest);
        }
        bytes memory list = _rndList(s, c, buy);
        if (list.length == 0) return false;
        uint256 p;
        if ((s >> 88) % 3 == 0) {
            // quote mode: a budget of what about `amount` is worth at the market's middle
            uint256 budget = 1 + _worth(amount, _mid(mid));
            p = (s >> 92) % 2 == 0
                ? OloOps.quoteW(buy, budget, mode)
                : OloOps.takeW(buy, budget, mode | OloOps.QUOTE | OloOps.FOK, budget);
        } else {
            p = (s >> 92) % 4 == 0 ? OloOps.fokW(buy, amount, mode, amount / 2) : OloOps.takeW(buy, amount, mode);
        }
        return _try(taker, address(book), 0, _takeData(c, list, p));
    }

    /// `amount` base wei at `tick` in quote wei, rounded down, at most 2^77 - 1 (a FOK tolerance's reach).
    function _worth(uint256 amount, uint256 tick) internal pure returns (uint256 q) {
        uint256 d = tick / 900_000;
        uint256 v = amount * (100_000 + tick % 900_000);
        q = d >= 43 ? v * 10 ** (d - 43) : v / 10 ** (43 - d);
        if (q >= 1 << 77) q = (1 << 77) - 1;
    }

    /// A router swap by a taker from its wallet over what rests in a version of a WETH/USDC market (`_rndVersion`: a
    /// third of the time an older one; the hop names that version's C), built as the SDK builds it: exact in selling
    /// base (the executable E the walk fills, FOK 0, the residual signed as dust) or spending quote (all of it in
    /// quote mode, FOK at the larger of what it leaves and the list's stop bound, what it leaves signed); exact out
    /// buying base (B', the smallest executable amount at least the request, by bisection; its over-buy signed) or
    /// receiving quote (a quote-mode sell of the widest budget, up to the request plus the list's stop bound, that
    /// sells as A', the smallest budget receiving the request, does; the over-receipt signed), a 1% pad on the input,
    /// refunded; or two hops USDT -> USDC -> WETH exact in (`_rndTwoHops`).
    function _rndRouter(uint256 s) internal returns (bool) {
        if (router == address(0)) return false;
        uint32 mid = [WETH_USDC, WETH_USDC_5, WETH_USDC_4][(s >> 20) % 3];
        MarketWord c = _rndVersion(s >> 100, mid);
        uint256 who = [T1, T3][(s >> 24) % 2];
        bool buy = (s >> 28) & 1 == 1;
        bytes memory list = _rndList(s, c, buy);
        if (list.length == 0) return false;
        uint256 hc = MarketWord.unwrap(c);
        address to = a[who];
        Plan memory p;
        uint256 kind = (s >> 32) % 3;
        if (!buy && kind == 0) {
            uint256 want = 1 + (s >> 40) % 2_000e6;
            (uint256 budget, uint256 sold,) = _sellFor(c, want, list);
            if (budget == 0) return false;
            (budget, sold,) = _sellBudget(c, budget, want, want + _stopOf(c, list, false), list);
            p = _plan(
                to,
                address(weth),
                address(usdc),
                sold + sold / 100 + 1,
                want,
                _legs1(hc, OloOps.takeW(false, budget, OloOps.QUOTE | OloOps.FOK, budget - want), list)
            );
        } else if (!buy) {
            uint256 amt = 1e15 + (s >> 40) % 1 ether;
            (uint256 e, uint256 out) = _sim(c, OloOps.takeW(false, amt, 0), list);
            if (e == 0) return false;
            p = _plan(to, address(weth), address(usdc), amt, out, _legs1(hc, OloOps.fokW(false, e, 0, 0), list));
        } else if (kind == 0) {
            uint256 amt = 1 + (s >> 40) % 2_000e6;
            (uint256 got, uint256 paid) = _sim(c, OloOps.quoteW(true, amt, 0), list);
            if (got == 0) return false;
            p = _plan(
                to,
                address(usdc),
                address(weth),
                amt,
                got,
                _legs1(
                    hc,
                    OloOps.takeW(true, amt, OloOps.QUOTE | OloOps.FOK, _max(amt - paid, _stopOf(c, list, true))),
                    list
                )
            );
        } else if (kind == 1) {
            uint256 want = 1e14 + (s >> 40) % 0.5 ether;
            (uint256 b, uint256 cost) = _overBuy(c, want, list);
            if (b == 0) return false;
            p = _plan(
                to,
                address(usdc),
                address(weth),
                cost + cost / 100,
                want,
                _legs1(hc, OloOps.fokW(true, b, 0, b - want), list)
            );
        } else {
            return _rndTwoHops(s, c, who, list);
        }
        return _tryRouter(who, _callOf(p));
    }

    /// Two hops USDT -> USDC -> WETH exact in over what rests: hop 0 sells the executable USDT over the bids of a
    /// version of USDT/USDC (`_rndVersion`; the random phase's, then the router scenario's bid at position 60 as a
    /// backup, which fills only in the version it rests in; FOK 0), hop 1 buys WETH in the version `c` names with all
    /// the USDC in quote mode (auto), its tolerance and the USDC kept what it is expected to leave.
    function _rndTwoHops(uint256 s, MarketWord c, uint256 who, bytes memory ask) internal returns (bool) {
        MarketWord cu = _rndVersion(s >> 110, USDT_USDC);
        bytes memory bids = bytes.concat(_rndList(s >> 64, cu, false), _ids(60, U - 10));
        uint256 amt = 1 + (s >> 40) % 2_000e6;
        (uint256 e, uint256 r0) = _sim(cu, OloOps.takeW(false, amt, 0), bids);
        if (e == 0 || r0 == 0) return false;
        (uint256 got, uint256 paid) = _sim(c, OloOps.quoteW(true, r0, 0), ask);
        if (got == 0) return false;
        Leg[] memory legs = new Leg[](2);
        legs[0] = Leg(MarketWord.unwrap(cu), OloOps.fokW(false, e, 0, 0), bids);
        legs[1] = Leg(MarketWord.unwrap(c), OloOps.takeW(true, 0, OloOps.QUOTE | OloOps.FOK, r0 - paid), ask);
        Plan memory p = _plan(a[who], address(usdt), address(weth), amt, got, legs);
        p.keep[0] = r0 - paid;
        return _tryRouter(who, _callOf(p));
    }

    /// A random router call from `who`: when it runs, the router's wallet holds nothing of it and no native ETH.
    function _tryRouter(uint256 who, bytes memory data) internal returns (bool ok) {
        ok = _try(who, router, 0, data);
        if (!ok) return false;
        for (uint256 id = idBase + 1; id <= book.tokenCount(); ++id) {
            require(
                IERC20Minimal(book.tokenAddr(id)).balanceOf(router) == 0,
                "devnet: a random swap left the router's wallet"
            );
        }
        require(router.balance == 0, "devnet: a random swap left native ETH in the router");
    }

    /// B' for an exact base output `want` over `list` in the version `c` names (OLO_INDEXING 6): the smallest amount
    /// the walk fills at least `want` of (then it fills exactly that), by bisection on the simulated walk; (0, 0) when
    /// the list cannot.
    function _overBuy(MarketWord c, uint256 want, bytes memory list) internal returns (uint256 b, uint256 cost) {
        (uint256 hiFill,) = _sim(c, OloOps.takeW(true, 2 * want, 0), list);
        if (hiFill < want) return (0, 0);
        uint256 lo = want;
        uint256 hi = 2 * want;
        while (lo < hi) {
            uint256 x = (lo + hi) / 2;
            (uint256 f,) = _sim(c, OloOps.takeW(true, x, 0), list);
            if (f >= want) hi = x;
            else lo = x + 1;
        }
        (b, cost) = _sim(c, OloOps.takeW(true, lo, 0), list);
        require(b == lo, "devnet: B' is executable");
    }

    function _rndMoney(uint256 s, uint256 who) internal returns (bool) {
        address token = [address(usdc), address(weth), address(wbtc), address(usdt), address(big)][(s >> 24) % 5];
        uint256 amount = 1 + (s >> 32) % 1e6;
        uint256 op = (s >> 28) % 3;
        if (op == 0) return _try(who, address(book), 0, abi.encodeCall(IOloBookCore.deposit, (token, amount)));
        if (op == 1) return _try(who, address(book), 0, abi.encodeCall(IOloBookCore.withdraw, (token, amount)));
        address to = a[M1 + (s >> 40) % 7];
        return _try(who, address(book), 0, abi.encodeCall(IOloBookCore.withdrawTo, (token, amount, to)));
    }

    /// Sends `data` from `who` if it does not revert when tried first (on a snapshot, as `who`).
    function _try(uint256 who, address to, uint256 value, bytes memory data) internal returns (bool) {
        uint256 snap = vm.snapshotState();
        vm.prank(a[who]);
        (bool ok,) = to.call{value: value}(data);
        vm.revertToState(snap);
        if (!ok) return false;
        vm.broadcast(pk[who]);
        (bool sent, bytes memory ret) = to.call{value: value}(data);
        if (!sent) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        return true;
    }
}
