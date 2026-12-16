// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";

/// One operation of a bulk as a test writes it. IBroker's bulk entries take an op stream (`runBulk`): `Ops.pack`.
struct Op {
    OpKind kind;
    uint256 k;
    uint256 params;
    uint256 amount0;
    uint256 amount1;
    bytes list;
}

/// The op stream IBroker's `runBulk` documents, as a client packs it: a header byte (the kind, SAME_KEY when the key
/// is the operation before's), the key unless SAME_KEY, the params word, a batch's two amount words, a take's 3-byte
/// list length and list; a Flip's header byte and its 67 bytes (`Flips.op`). `amount0`, `amount1` and `list` of any
/// other kind are not packed.
library Ops {
    uint8 internal constant SAME_KEY = 0x80;

    function pack(Op[] memory ops) internal pure returns (bytes memory s) {
        uint256 prev;
        for (uint256 i; i < ops.length; ++i) {
            Op memory op = ops[i];
            if (op.kind == OpKind.Flip) {
                // its header byte and its 67 bytes (`Flips.op`); no key: the next operation's SAME_KEY compares
                // with the key before it
                s = bytes.concat(s, bytes1(uint8(op.kind)), op.list);
                continue;
            }
            if (op.kind == OpKind.Stream) {
                // its header byte (bit 7 AUTO when `params` is not 0), its length in 3 bytes and the book's multicall
                // data (`list`); no key: the next operation's SAME_KEY compares with the key before it
                s = bytes.concat(
                    s, bytes1(uint8(op.kind) | (op.params != 0 ? SAME_KEY : 0)), bytes3(uint24(op.list.length)), op.list
                );
                continue;
            }
            bool same = i != 0 && op.k == prev;
            s = bytes.concat(s, bytes1(uint8(op.kind) | (same ? SAME_KEY : 0)));
            if (!same) s = bytes.concat(s, bytes32(op.k));
            s = bytes.concat(s, bytes32(op.params));
            if (op.kind == OpKind.Batch) s = bytes.concat(s, bytes32(op.amount0), bytes32(op.amount1));
            if (op.kind == OpKind.Take || op.kind == OpKind.TakeAndRest) {
                s = bytes.concat(s, bytes3(uint24(op.list.length)), op.list);
            }
            prev = op.k;
        }
    }
}

/// A bulk's `Stream` operation as a test writes it: the book's multicall `data`, AUTO or the account alone.
library Streams {
    function op(bool auto_, bytes memory data) internal pure returns (Op memory) {
        return Op(OpKind.Stream, 0, auto_ ? 1 : 0, 0, 0, data);
    }
}

/// A bulk's `Flip` operation as a test writes it (IBroker `runBulk`): the strategy, the market's current C, the pair's
/// id and its version's tag, the probes, the take it feeds (0 the first of a stream's TAKE ops; a typed take is 0) and
/// the entry of that take's list its rest is written into (NO_ENTRY: none).
library Flips {
    uint16 internal constant NO_ENTRY = 0xffff;

    function op(address strategy, uint256 c, uint32 pairId, uint56 tag, uint8 probes, uint8 take, uint16 entry)
        internal
        pure
        returns (Op memory)
    {
        return Op(OpKind.Flip, 0, 0, 0, 0, abi.encodePacked(strategy, c, pairId, tag, probes, take, entry));
    }
}

/// The Broker's action bits, as IBroker documents them: the clone has no getter for them.
library Acts {
    uint16 internal constant PLACE = 1;
    uint16 internal constant MODIFY = 2;
    uint16 internal constant CANCEL = 4;
    uint16 internal constant CLAIM = 8;
    uint16 internal constant TAKE = 16;
    uint16 internal constant TAKE_REST = 32;
    uint16 internal constant ALL = 63;
}

/// A relayed bulk's EIP-712 digest, computed the way a client computes it from IBroker's `domainSeparator` docs: the
/// clone has no getter for the ops' hash or the digest.
library BrokerSig {
    bytes32 internal constant BULK =
        keccak256("Bulk(uint8 settlement,bytes ops,uint64 generation,uint256 nonce,uint64 deadline)");

    /// The digest of `ops` packed (`Ops.pack`).
    function digest(
        IBroker broker,
        Settlement settlement,
        Op[] memory ops,
        uint64 generation,
        uint256 nonce,
        uint64 deadline
    ) internal view returns (bytes32) {
        return digest(broker, settlement, Ops.pack(ops), generation, nonce, deadline);
    }

    /// The digest of an op stream: EIP-712 hashes the `bytes` member as `keccak256(stream)`.
    function digest(
        IBroker broker,
        Settlement settlement,
        bytes memory stream,
        uint64 generation,
        uint256 nonce,
        uint64 deadline
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(BULK, uint8(settlement), keccak256(stream), generation, nonce, deadline)
        );
        return keccak256(abi.encodePacked(hex"1901", broker.domainSeparator(), structHash));
    }
}
