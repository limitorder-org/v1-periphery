// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IBroker, Settlement} from "./IBroker.sol";
import {BrokerDelegates} from "./BrokerDelegates.sol";

/// @title BrokerSigned
/// @notice A bulk signed off chain by the owner or a delegate, which anyone may relay (`relayBulk`): the EIP-712 digest
/// it signs, and the check that a signature is the signer's, of its current generation, and not used before.
///
/// The digest binds the settlement, the op stream's bytes, the signer's generation (0 for the owner), a nonce and a
/// deadline, under this clone's domain (its address and the chain). A signature is 65 bytes, low-s, v 27 or 28. Each
/// signer has one sequential nonce (`signedNonce`), spent by the relay; `invalidateNonces` skips it forward, voiding
/// every signature below. The digest's parts have no getter: a signer computes them as IBroker's `domainSeparator`
/// says.
///
/// A nonce is 64 bits and lives where the relay already reads: a delegate's in its seat (`Delegate.nonce`), next to the
/// generation it checks, the owner's in slot 0 (`_ownerNonce`). 2^64 - 1 is the last value a nonce takes: it relays
/// nothing more.
abstract contract BrokerSigned is BrokerDelegates {
    uint256 private constant _NONCE_MAX = type(uint64).max;

    uint256 private constant _S_BOUND = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;
    bytes32 private constant _DOMAIN =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant _NAME = keccak256("Broker");
    bytes32 private constant _VERSION = keccak256("1");
    bytes32 private constant _BULK =
        keccak256("Bulk(uint8 settlement,bytes ops,uint64 generation,uint256 nonce,uint64 deadline)");

    /// @inheritdoc IBroker
    /// @dev No lock: it writes the caller's own nonce and calls nothing. Any caller's: an address not seated writes the
    /// nonce field of its empty seat, where a later seating finds it.
    function invalidateNonces(uint256 next) external {
        if (next <= signedNonce(msg.sender) || next > _NONCE_MAX) revert BadNonce();
        if (msg.sender == _owner()) _ownerNonce = uint64(next);
        else _delegates[msg.sender].nonce = uint64(next);
        emit NoncesInvalidated(msg.sender, next);
    }

    /// @inheritdoc IBroker
    function signedNonce(address signer) public view returns (uint256) {
        return signer == _owner() ? _ownerNonce : _delegates[signer].nonce;
    }

    /// @inheritdoc IBroker
    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(_DOMAIN, _NAME, _VERSION, block.chainid, address(this)));
    }

    /// @dev The signer of a relayed bulk, its nonce spent: before `deadline` (Expired), a valid signature
    /// (BadSignature), the owner's at generation 0 or a seated delegate's at its seated generation (BadGeneration), at
    /// the signer's next nonce (BadNonce).
    function _useSignature(
        Settlement settlement,
        bytes calldata ops,
        uint64 generation,
        uint256 nonce,
        uint64 deadline,
        bytes calldata signature
    ) internal returns (address signer) {
        if (block.timestamp > deadline) revert Expired();
        signer = _recover(_digest(settlement, ops, generation, nonce, deadline), signature);
        // a nonce at the last value relays nothing: one more would not fit its 64 bits
        if (signer == _owner()) {
            if (generation != 0) revert BadGeneration();
            if (nonce != _ownerNonce || nonce == _NONCE_MAX) revert BadNonce();
            _ownerNonce = uint64(nonce + 1);
        } else {
            // the seat's word holds the generation and the nonce: one read, and one write to a word already set
            Delegate storage d = _delegates[signer];
            if (!d.active || d.generation != generation) revert BadGeneration();
            if (nonce != d.nonce || nonce == _NONCE_MAX) revert BadNonce();
            d.nonce = uint64(nonce + 1);
        }
    }

    function _recover(bytes32 digest, bytes calldata signature) internal pure returns (address signer) {
        if (signature.length != 65) revert BadSignature();
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (uint256(s) > _S_BOUND || (v != 27 && v != 28)) revert BadSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert BadSignature();
    }

    /// @dev The EIP-712 digest a relayed bulk signs: `ops`, the op stream, a `bytes` member hashed as `keccak256(ops)`.
    function _digest(Settlement settlement, bytes calldata ops, uint64 generation, uint256 nonce, uint64 deadline)
        internal
        view
        returns (bytes32)
    {
        bytes32 structHash =
            keccak256(abi.encode(_BULK, uint8(settlement), keccak256(ops), generation, nonce, deadline));
        return keccak256(abi.encodePacked(hex"1901", domainSeparator(), structHash));
    }
}
