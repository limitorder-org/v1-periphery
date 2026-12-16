# Broker and FlipStrategy

Combined account layer for one OloBook, the core in `lib/v1-core` (v1-core 8ae05c4): its CALLBACK settle flag, AUTO on
takes, `takeAndPay` and `settlePositionToAddress` (with its batch bit) are what the Broker pays with. Every trade that
needs the owner's tokens runs with AUTO | CALLBACK, the book taking the Broker-keyed account first and the rest from the
owner's wallet by the clone's callback (Custody), and an OwnerWallet claim or cancel, single or batch, pays straight to
the owner (Settlement). A caller still sets no settle flag: the clone refuses CALLBACK in an operation's word as every
settle flag (`SettleFlagRejected`), and a take's AUTO and CALLBACK mode bits (`BadFlags`), and sets AUTO | CALLBACK
itself. Broker and Flip read markets through the core's `src/interfaces/MarketWord.sol`.

A clone keeps the bytecode it was deployed with: a newer Broker is a new clone ("Migration").

## What a clone is

`BrokerFactory` deploys one `Broker` implementation for one book, then an
EIP-1167 clone per owner. Create writes the owner and nothing else: no delegate, no module, no
allowance.

The clone is the book's `msg.sender` and the maker of every order. Trading tokens sit in the owner
wallet or in the book account keyed by the clone. The clone is not a third balance.

`FlipStrategyFactory` is separate, deployed for one BrokerFactory (`brokerFactory()`): a strategy clone is created
only for that factory's clones, only when an owner opts in, at most one per Broker clone, and the owner then adds that
address as one of the ten delegates. Anyone calls `flip` (a taker, through
OloRouter's FLIPS hops, in the transaction that takes the rest): callers are not delegates.

## Custody

Checked against this Core:

- The book pulls only from `msg.sender` (the clone), and with CALLBACK asks the clone alone. There is
  no direct credit from the owner wallet into the Broker-keyed account.
- The owner approves the **clone**. A trade's pull is the book's own: an operation its caller sends
  with AUTO (the book's settle flag, in the word's flags byte or a take's mode), the clone sends to the
  book with AUTO | CALLBACK; the book takes what it can from the Broker-keyed account and asks the clone
  for the rest (`oloPayCallback`), and the clone `transferFrom`s it from the owner straight to the book,
  which checks it received exactly that (`FeeOnTransfer` otherwise). The clone's own token balance never
  moves. When the owner's transfer fails, the clone reads why: `AllowanceShort`, `WalletShort`, or the
  token itself (`TokenCallFailed`). The callback answers only the book, only while one of the clone's
  trading calls holds its lock (the clone keeps the acting address in its reentrancy lock's transient
  word for the whole call). `depositToBook` (the owner's) is the book's DEPOSIT op settled
  the same way (`multicall` with CALLBACK): the book asks the clone for the amount and the owner's
  tokens go straight into the book; the clone neither holds nor approves anything. A token the book
  never registered and a zero amount are refused as the book's own `deposit` refuses them
  (`UnknownToken`, `ZeroSize`), and one of 2^128 or more too (`AmountOverflow`): the DEPOSIT op carries
  128 bits, while the book's accounts hold up to 2^255 - 1, so a larger deposit goes in parts.
- What is pulled. An operation that pays (`place`, `amend`, `take`, `takeThenRest`, `manageBatch`, and
  the same kinds in a bulk) sent with AUTO pulls what the account lacks, as the book works it out: a
  place's escrow (the stored amount for an ask, its quote rounded up at the tick for a bid), an amend's
  increase, a take's input, a batch's escrow, less the free balance. Its own words bound what it pays;
  there is no amount to size (see "AUTO or not"). Without AUTO the account alone pays, and the book
  reverts the whole call when it is short. A cancel or a claim pulls nothing and carries no flag.
- A failed action reverts the pull.
- The owner's ERC-20 allowance to the clone is the one limit on pulls from that wallet, shared by the
  owner's own calls and every delegate's: the clone keeps no cap of its own, per delegate or in all
  (see "Exposure and emergencies"). Only the amount the book actually takes from the wallet draws on
  it; tokens already in the clone's book account do not.
- `withdraw` and `rescueToken` are owner-only. Withdraw sends book free balance to the current owner.
  Rescue sends tokens that were sent to the clone itself, also to the current owner. Neither accepts a
  recipient argument. An amount of `type(uint256).max` means the whole balance, read when the call runs: the book
  account's for `withdraw` (`UnknownToken` for a token the book never registered), the clone's own for `rescueToken`.
  An empty balance returns without a call or an event. A series that empties the clone (`ownerSeries` of a withdrawal
  per token) therefore needs no balance read before it is signed. The clone takes no native currency: the book never sends it any, and a plain
  transfer reverts.

Fee-on-transfer tokens revert: the book refuses a delivery of anything but the amount it asked
(`FeeOnTransfer`). Rebasing and other non-standard tokens are not supported. A zero clone balance is the invariant of supported flows, not of a forced transfer.

## Settlement

`Settlement.Internal` (0) is the default. `Settlement.OwnerWallet` (1) is the other value. One
value covers a standalone claim or cancel, and one value covers every claim and cancel in a bulk.
There is no per-item field.

OwnerWallet applies only to cancel and claim, including a batch cancel or claim. A batch replace
or batch modify can release escrow, and that release stays in the book even if the call's flag is
OwnerWallet. To send that escrow to the owner, cancel (or claim) it, or use the owner withdraw
for free balance that is already in the book.

An OwnerWallet claim or cancel pays the release out before the next operation in the same bulk.
A later place in that bulk cannot reuse that release. It spends free balance that was already in
the book, and anything more is a new pull, which spends the owner's current allowance, a delegate's
as the owner's own. Leaving the claim internal does not create that pull.

An OwnerWallet claim or cancel is paid by the book straight to the current owner
(`IOloBookRelease.settlePositionToAddress`): the release never enters the clone's account, so
preexisting free balance is never part of it. The book gets only what `claim` and `cancel` read, the
position and the tag, and the cancel bit from the op's kind; bits 40-205 of the word are cleared, so
a delegate allowed to claim cannot turn a claim into a cancel, nor a position's release into a batch
slot's (bit 205). An OwnerWallet batch cancel or claim is paid the same way, by the same entry with
its batch bit set: the book gets the kind, the slot, a cancel's mask and the tag, every other bit
cleared, so it settles exactly what the same operation under Internal would.
Take, take-and-rest, place, and modify ignore the flag. A batch post, replace, or modify ignores it
too.

If the owner's wallet cannot receive a release (the token refuses the transfer to it), the
OwnerWallet call reverts whole and the order stays as it was. The same claim or cancel with
Internal releases it into the clone's account, which holds up to 2^255 - 1 per token, more than any
one release owes (AmountOverflow past it); the owner withdraws it
once the token allows. The broker does not fall back to Internal by itself: where the funds land is
the caller's choice.

Core's `WALLET` bit, and a `CALLBACK` bit of the caller's, revert `SettleFlagRejected`; `AUTO` is the
caller's (Custody), and a cancel or a claim carries no flag at all. The book's multicall runs only as a bulk's Stream
operation ("Streams"), with no settle flag of the caller's but AUTO, and no WITHDRAW. A second delegate, or a raw flag,
cannot choose a recipient.

If a bulk claims and then places, the claim's release is paid to the owner before the place when
the flag is OwnerWallet, so the place pulls afresh and the release is not also left in the book.
Internal leaves the release in the book and the place spends it with no new pull.

## Streams: the book's multicall in a bulk

A bulk's `Stream` operation (`OpKind` 7) is the book's own `multicall` data, run as one book call: its PLACE, CANCEL,
CLAIM, MODIFY and TAKE ops (a TAKE with REST is `takeThenRest`), the TAKE ops first as the book requires. The book takes
one lock, logs each take's Take and one Ops event for the rest, and settles one net amount a token, so what a CLAIM or a
CANCEL releases pays for a TAKE or a PLACE in the same stream, and with AUTO the wallet is asked once a token for what
the account lacks. "Claim these fills, then buy" is one stream, its TAKE first and its CLAIMs after it.

- Layout: the header byte (7; bit 7 is AUTO here, the account first and then the owner's wallet, as a single
  operation's AUTO), the stream's length in 3 bytes, then the multicall data as the book reads it (a header of market
  words, K or a version's C, then the ops). It names no key: a header word of 0 is the bulk's current key (the key of
  the last operation that named one, or under `listOpenAndRun` the market it listed), and SAME_KEY after a stream is
  the key of the operation before it. Each op counts toward the bulk's 64.
- Who may run it: each op needs the action its own entry needs (place, amend, cancel, claim, take, or take-and-rest for
  a TAKE with REST), on every market the header names (a scoped delegate needs each allowed). A delegate's pull draws
  on the owner's allowance, as any operation's.
- Refused before the book (`BadStreamOp`): a DEPOSIT op (the owner's `depositToBook` is the deposit) and a WITHDRAW
  op (it would pay the clone); a CANCEL or CLAIM under OwnerWallet (the multicall releases into the account alone, not
  where the bulk's settlement says); any other code, an op cut short, a market index past the header, a stream of no
  op. The book checks the rest as for a single call.
- No return values: a PLACE that probed past busy positions is logged in the Ops event at the position it landed in.

When it pays (steady state, the account funded, `GasBenchBrokerSteadyState`; with pulls, `GasBenchBrokerHosting`):

| Bulk | As operations | As one Stream |
| --- | ---: | ---: |
| 2 places | 61,539 | 66,571 |
| 8 places | 127,023 | 115,217 |
| claim 1 fill, then take | 66,582 | 70,599 |
| claim 4 fills, then take | 101,730 | 99,558 |
| 2 bids, each pulling its escrow | 132,787 | 130,606 |
| 8 bids, each pulling its escrow | 335,227 | 282,239 |

A stream costs about 5k more to start (the book's multicall, and a TAKE op's walk in the extension) and about 2.5k less
an op, and pulls once a token rather than once an operation: from about three pool ops, or two pulls of one token, it
costs less. A batch slot's operations, and OwnerWallet releases, stay operations of their own.

## Flips in a bulk: JIT for the clone's own takes

A bulk's `Flip` operation (`OpKind` 8) is a FlipStrategy's `flip`, run by the clone just before one of its own takes,
as OloRouter's FLIPS hop runs it before a swap. The owner, a delegate and a relayed bulk can then take another clone's
Flip to Make leg at the size the flip gives it. That size is the leg's JIT size, its other leg's fills not yet flipped.
Without it, only the router could reach it, and the router can neither claim nor rest for the clone. So "claim these
fills, flip that pair, then takeThenRest" is one bulk, and one transaction.

- Layout: 68 bytes, no key and no params. The header byte is 8, with bit 7 clear (0x88 is `BadOps`). Then come the
  strategy (20 bytes), the market's current C (32), the pair's id (4), its version's tag (7; 0 for C's own version),
  the probes (1), the take (1) and the entry (2).
- Run: at once, `flip(c, id | tag << 206, 0, probes)` on the strategy. This is anyone's call; it is the call a FLIPS
  hop makes.
- Patch: the bulk's next take reads the flip's result. That take is a typed `Take` or `TakeAndRest` (take 0) or a
  `Stream` (its TAKE op number `take`, 0 the first). If the flip returns a position on the side that take takes
  (REST_KNOWN | REST_BID | the position; a sell takes bids, a buy asks), the clone writes the position into the first 4
  bytes of the pool entry at byte `entry` of the take's list, in a memory copy, before the book reads it. The take then
  reaches the leg wherever the book rested it. An entry of 0xffff writes nothing.
- Skipped, not reverted: a flip that reverts, returns less than two words, or returns anything but a position and its
  side. The entry then keeps the position the caller named, and the take's own words (amount, maxLeft, limit) bound
  what it fills.
- `BadFlip`: a Flip that no take follows in its bulk; an entry whose 8 bytes do not lie inside its take's list; a take
  index past the stream's TAKE ops (or not 0 for a typed take); the book named as the strategy.
- Who may run it: a Flip has no action bit of its own, since anyone may flip. The take after it is checked as it always
  is (take, or take-and-rest), so a delegate needs nothing new, and the Flip makes the take no wider. Each Flip counts
  toward the bulk's 64 operations. SAME_KEY after it is the key of the last operation that named one.
- Its own clone's pairs: the flip runs while this clone holds its lock. A strategy that calls back into this clone is
  `Locked`, so a flip of this clone's own pair fails and is skipped.

The pending flips' results live in transient storage (one slot per Flip, from `keccak256("olo.broker.flips") - 1`).
A take reads only the flips its own bulk wrote since the bulk's previous take, so a value left over from an earlier
call in the transaction is never read. A take with no Flip before it in the bulk makes no copy and no read.

## One transaction

`ownerSeries(calls)` runs the owner's own calls on the clone, in order, in one transaction: each is `abi.encodeCall` of
an entry (`addDelegate`, `allowMarket`, `updateDelegate`, `depositToBook`, `withdraw`,
`runBulk`, ...), run as the owner's direct call with its own checks (a delegatecall to the implementation), and the first
that reverts reverts the whole with its reason. A delegate seated and allowed its markets is one transaction
rather than one each; so are several deposits, several withdrawals, or a deposit and a bulk. It sends no value (a
listing with a fee is `listOpenAndRun` itself) and is not the book's multicall. Its selector sorts before every other
entry's, so only `book()`'s dispatch moves.


`listOpenAndRun`, called on the clone by its owner (`NotOwner` for anyone else, the factory included), lists a market
and runs the op stream as the owner's bulk on the key just returned: a typed operation's key in the stream is
ignored, and every operation may leave its key out (SAME_KEY), the first too. A `Stream` operation's header words that
are 0 are the new key; a header word that is not 0 names its own market, as in `runBulk` (the owner's own call). `msg.value` is forwarded as the listing fee and must match
`listingFee`. A failing op reverts the listing. The ERC-20 allowance for any pull is still a prior transaction. Listing
stays permissionless on the book. This path does not add a timelock and does not touch Sentinel. It lists an open market
(`listMarketQuote`). The key it stamps has proprietary bit 170 clear.

## Proprietary markets

The core admits `msg.sender` on a proprietary market. Broker calls the book,
so the admitted address is the clone: the owner and a delegate are not. There is
no remap onto the owner wallet.

The book asks a maker on place, modify, a batch post, replace, or modify, and on
`takeThenRest` when a remainder rests. It asks a taker on `take` and on the fills
of `takeThenRest`. Cancel, claim, a batch cancel, and a batch claim are not asked.
A clone the policy has stopped admitting can still exit, and an order it already
rested can still be filled. A word that clears bit 170 is not that market's K (the book's
`UnknownMarket`), and one that sets it on an open market's key is `NotAdmitted`; either reverts the
whole call, its pull included.

`listOpenAndRun` does not list a proprietary market. `listMarketQuoteProprietary`
stays a direct book call. Its lister is that call's `msg.sender`. Allowing the
owner, or the clone, is a book-owner action (`setProprietaryListingAllowed`,
a sentinel op when the sentinel owns the book). The Broker adds neither a
listing entry nor a second revocation mode.

## Batch sides and flash

Each batch sub-order has its own side. Params bits 136–139 are `s_i` (1 a bid).
The stored word keeps `D_i` at bits 246–249. Bit 3 of a batch kind is not a
slot-wide side: the book rejects kinds 5–15 as `BadBatch`, and the broker
rejects that word as `BadBatchKind` before it pulls. A mixed post sent with AUTO
pulls base for its asks and quote for its bids.

`flash(token, amount, data)` is a book entry. It credits and then debits the
caller of `flash`. Broker does not expose it and does not implement
`oloFlashCallback`, so a delegate cannot flash the clone's book balance through
the broker. The taker fee may be 100%. A quote-mode sell at that fee reverts `SellBelowFee`
in the book when it would fill, and the caller's pull reverts with it.

`BrokerFactory.create(owner)` writes the owner into the clone's code; no storage, no delegate and no module.
`createWith(delegates, modules)` makes a clone owned by the caller (`msg.sender`) in one transaction.
Each `ModuleSetup` names an `IBrokerModuleFactory`, which makes a module for the new clone, funded with
that entry's `value` (the values must sum to `msg.value`: `UnexpectedValue`); modules are seated first,
on their entries' terms (`expiry` required), then `delegates`, at most ten seats
in all. A module is seated only when its factory's `book()` is this factory's book and the module reports
this book, the new clone and the caller as its owner (`WrongModuleFactory`); those are the contracts' own
views, so name module factories you trust. The broker layer defines `IBrokerModule` and
`IBrokerModuleFactory` (`src/broker/IBrokerModule.sol`) and knows no module type, so hosting depends on
broker and never the reverse: `FlipStrategyFactory.createModule` makes a FlipStrategy, `init` empty for a
disabled one or `abi.encode(FlipPolicy)` for its policy, owned by the clone's owner (read from the clone,
whose owner is in its code from its creation), and only for a clone its own factory is creating
(`NotBrokerFactory`); its entry's `value` must be 0 (`UnexpectedValue`: a strategy holds no native currency).
`FlipStrategyFactory.create(broker)` makes one for a running clone, called by that clone's owner only
(`NotBrokerOwner`). Either refuses a clone that already has a strategy from that factory (`StrategyExists`);
`strategyOf(broker)` names it. Allowance is not granted here, and a strategy needs none.

`createAt(owner, salt)` and `createWithAt(delegates, modules, salt)` are `create` and `createWith` at an address known
before the clone exists: CREATE2, its salt `keccak256(abi.encode(msg.sender, salt))`. `cloneAddress(creator, owner,
salt)` returns that address (for `createWithAt`, the owner is the creator). The salt binds the caller, so a front-runner's
call with the same `salt` lands at another address. The owner is in the creation code, so the address also binds the
owner. An owner can approve tokens to the address before the clone exists. A wallet that batches calls (EIP-5792) can
send the approvals and the creation in one confirmation. `CreateFailed` means the address already holds a clone; pick
another salt. `create` and `createWith` deploy with CREATE.

## Delegates

At most 10 active delegates. The owner is not one of them. A strategy counts as one.

A trading action is custody. A delegate with any of place, modify, take or take-and-rest can move what
it can reach to itself by trading against its own orders at a far tick: the broker checks no reference
price, and a take fills the orders it names whatever the market. See "Exposure and emergencies" below
for what that is and how the owner bounds it.

`addDelegate(who, allMarkets, actions, expiry)` seats `who` with the scope given, as `updateDelegate`
writes it: the action bits (place 1, amend 2, cancel 4, claim 8, take 16, take-and-rest 32; 0 or any
other bit is `BadActions`), every market if `allMarkets` or else only those `allowMarket` names, until
`expiry`, any unix time after the block's (`BadExpiry` otherwise). It does not grant withdraw, admin,
approve, or rescue. A seat without `allMarkets` runs nothing until a market is allowed (`MarketDenied`),
so an owner wallet that sends one call per transaction seats a scoped delegate in this order: seat it
with `allMarkets` false and its final actions, then allow its
markets (`allowMarket`, or `updateDelegate` to turn `allMarkets` on). No transaction in between leaves
it wider than meant. Seating it with every market first and narrowing it afterwards would leave it,
between those transactions, free to trade the clone's holdings in any market and to pull up to the
owner's whole allowance (see "Exposure and emergencies"); the same holds for a re-seat, which inherits
no allowlist. Each seating, by `addDelegate` or by the factory, logs `DelegateAdded(who,
seat)`: the seat as it starts, its expiry, generation, action bits and allMarkets in one word (`IBroker`
gives the layout). A short-lived key (a browser's, an agent's) is a short expiry the owner picks:
the clone sets no bounds of its own, since the owner could set any other. A bulk, the delegate's own or
a relayed one, needs no bit of its own: each operation in it is checked as the same single call.

Authorization is one mapping read of `msg.sender`, plus the allowlist below. The market argument
is the key K, C with the tag bits clear. The broker does not read the market or the order again:
the book does. A word that is not a listed market's K is the book's `UnknownMarket` (`MarketFrozen`
for an older version where a new order would rest); an order the clone does not own is
`NotOrderOwner`; and a word naming another market finds no order, since the book hashes an order's
slot from C. Cancel, amend, and claim carry the version tag in params bits 206-255 and read that
version's order. `amend` is the book's `modify`, named for its selector: the clone's dispatcher compares
selectors one after another in ascending order, about 22 gas each, and `amend` sorts among the trading
entries, before the admin ones.
Take's list comes before params, matching the book. The entry is `takeThenRest`; its operation kind is `TakeAndRest`.
When `allMarkets` is false, the allowlist is `marketAllowed[who][generation][marketId]`. A later
listing is included only while `allMarkets` is true.

Revoke frees the slot, expired or not. Re-adding uses a new generation, so the old allowlist and the
old signatures do not apply: only the seated generation acts. An expired
delegate stays in the slot until revoked.

Pause blocks delegates, including pulls. The owner can still withdraw, rescue, and trade. The pause is
copied into every seat, so a delegate's call checks only its own seat (which it reads anyway) and never
reads the clone's shared word. `setPaused` therefore writes each seated delegate's seat: about 47,800 gas
with no delegate and about 104,000 with ten. A delegate seated while paused starts paused.

### Exposure and emergencies

The broker sets no loss limit of its own; the owner does. What one delegate can lose, if its key is
taken, is what it can reach:

- the clone's book holdings in the markets it may use: its free balance of those tokens, and through
  cancel, claim or modify, the escrow and proceeds of the clone's orders there. With `allMarkets` on,
  and listing permissionless, that is every token the clone holds in the book;
- plus what the owner's allowance to this clone still lets it pull of each token it may trade: the
  allowance is the one bound on that, the same for every delegate and for the owner's own calls.

It cannot withdraw, rescue, approve, or name a recipient. The owner bounds the rest:

- **Allowance.** The owner's allowance to the clone is the one bound on wallet pulls, shared by the
  owner's own calls and every delegate's: the clone keeps no cap of its own, per delegate or in all. So
  the allowance is the budget. Approve what the clone may draw rather than the maximum while a delegate
  that pays (place, amend, take or take-and-rest) is seated: a finite allowance falls by each pull, the
  owner's own included, and at 0 every operation runs on the account alone (`AllowanceShort` past it); a
  maximum allowance (`type(uint256).max`, which most tokens never decrease) lets any one such delegate
  pull the wallet's whole balance of the tokens it may trade. Lower it, or revoke it, to stop pulls: the
  token's own `approve`, one transaction a token (not a call of the clone, so not part of an
  `ownerSeries`; a token that refuses a change from one nonzero allowance to another, USDT, takes two,
  through 0). Lowering it is any ERC-20 allowance's race: a pull that lands first spends the old
  allowance and then finds the new one, so lower it through 0, or pause first.
- **No cap per delegate.** The delegates of one clone share its allowance: none can be held to less of
  the wallet than another, and none can be kept to the account while another pulls. A key that needs a
  budget of its own gets a clone of its own (below).
- **Book balance.** Settle claims and cancels as OwnerWallet and `withdraw` proceeds, so free balance
  does not pile up where trading delegates sit.
- **Scope.** Seat a scoped delegate with `allMarkets` off and only the actions it needs, then let
  `allowMarket` list its markets (see "Delegates"). `updateDelegate` narrows a seated one (cancel
  and claim only, say) and turns `allMarkets` off.
- **Expiry.** Every seat ends at the expiry the owner gives; give a browser or agent key a short one.
- **A separate clone.** Give a high-risk key (a browser session, an agent) its own clone from
  `factory.create`, with a small approval of its own, and no seat on the main clone: the one way to
  give a key its own wallet budget. Its loss is then that clone's holdings plus what its allowance still
  allows, whatever it trades.

Revoke and pause stop a loss; they do not cap one. A leaked key can act in one transaction, before
the owner's does. When a key is suspected:

1. `setPaused(true)`. One transaction stops every delegate path: direct calls, relayed bulks, pulls,
   and flips (a strategy is a delegate). Seats and allowlists stay.
2. `revokeDelegate` each key at risk. Pause does not retire signatures; revoke does: the generation
   is revoked, so bulks it signed no longer relay (`BadGeneration`), and its allowlist goes with the
   generation. At most ten seats, and nothing runs while paused.
3. Lower or revoke the allowance if pulls should stop for good (the token's `approve`, one a token).
   Pause already stops a delegate's pulls; the allowance stays until the owner changes it.
4. `setPaused(false)`. The remaining delegates and strategies resume as they were.

An owner wallet that batches calls (a smart account, EIP-7702) can do these in one transaction.

These steps are the owner's, against a delegate's key. The owner's own key has no such remedy: whoever
holds it is the owner. Every withdrawal, rescue and OwnerWallet release pays the owner's wallet, which
that key controls, and the owner cannot be changed (no transfer, below). A leak of the owner's key loses
that wallet and what its clones hold; withdrawing first only moves the funds into the wallet the thief
controls. Make the owner of a clone that holds much a multisig or a smart account, so that no single key
is the owner.

The owner is fixed when the clone is created: the factory writes it into the clone's code, in the 20 bytes after
the clone's 45-byte EIP-1167 proxy, and the clone reads it from there (about 100 gas) instead of from storage (2,100
for a transaction's first read). Every owner call saves that read. There is no transfer function. A FlipStrategy's
owner is its clone's, written into the strategy's code the same way when it is made. To move to a new wallet, create a new clone
for it: cancel the old clone's orders (or let them fill and claim them), withdraw its book balances, and seat the
delegates and strategies again on the new clone. The proxy part of the clone is the standard EIP-1167 code, so an
explorer still recognizes the clone as a proxy and shows the implementation's verified source.

Signed bulks use EIP-712 domain name `Broker`, version `1`, this chain, and this clone. The struct is
`Bulk(uint8 settlement,bytes ops,uint64 generation,uint256 nonce,uint64 deadline)`. `ops` is the op stream as relayed
(IBroker `runBulk`), which EIP-712 hashes as `keccak256(ops)`, so a relayer cannot change what a signed bulk does, its
AUTO flags included, and a wallet's `eth_signTypedData` takes the stream as it is. Two streams that run the same
operations (a key written out where it could be left out) are two signatures. The clone has no getter for the digest: a
signer computes it, `domainSeparator()` being the clone's. The owner signs with generation 0. A delegate signs its
current generation. Nonces are per signer. `relayBulk` reverts `Expired` once `block.timestamp > deadline`, and any
signer's bulk once its nonce is used. `invalidateNonces(next)` moves the caller's own nonce forward, retiring every bulk
it signed below `next` (`NoncesInvalidated`; `BadNonce` unless `next` is above the current nonce and at most 2^64 - 1).
A nonce is 64 bits, though the struct types it `uint256`: at 2^64 - 1 a signer relays nothing more. A delegate's nonce
is kept in its seat and runs on across renewals and new seatings; no owner write to the seat moves it, so a used bulk
stays used.

A delegate's seat expiring pauses its signed bulks; it does not end them. While the seat is expired, a
relay reverts `DelegateExpired` (as any call of an expired delegate). `updateDelegate` renews the seat
in the same generation, and every bulk it signed with a deadline still ahead and a nonce not yet used
can be relayed again: a renewed seat resumes its pending bulks, by design. To end them for good, the
signer calls `invalidateNonces`, or the owner revokes the seat (`revokeDelegate`, then a new seating: a
new generation, whose allowlist is set again). A relay tried while the seat was expired
reverts, but its calldata, signature included, is public from then on: anyone can relay that bulk after
a renewal.

The signed `ops` is the op stream's bytes, so an EIP-712 wallet shows them as hex, not what the bulk does. A signer, or
the client signing for it, builds the operations itself, shows each one decoded (its kind, market, side, tick, amount
and flags, AUTO included), packs the stream from them, and never signs a digest or a stream someone else handed it (a
relayer's included). Typed operations in the struct would not make a wallet's view readable: `k` and `params` are packed
words.

**Known issue: a signed Modify names a position, not an order.** A Modify (an amend) names its order by market and
position only, and the book's `modify` moves whatever order the clone holds in that position, on that order's own side:
the signed tick and size do not say which side was meant, and neither the book nor the clone checks one. Positions are
reused: a position frees when its order fills whole and is claimed (an FTM leg's, at each full fill that flips, see
"FlipStrategy" below), and anyone, the owner, another delegate or the signer may rest in it. A signed Modify that lands after its position changed hands moves
the new order, whatever its side. For example, a delegate signs a Modify moving the clone's ask at price 1.0 up 1,000
ticks (about 1%), and it is not relayed yet. The ask fills (1 LOT sold for 1,000,000 quote wei), its position frees,
and a bid of the clone rests there below the price. The stale Modify, relayed now, moves that bid 1,000 ticks above the
price it sold at, and the next taker sells the LOT back to the clone for 1,009,949. For this, the bulk must still be relayable when it lands:
its deadline ahead, its nonce unused, and its signature where a relayer can reach it. That can be a relayer holding it
back, a relay that reverted and left its calldata public, a seat renewed with its pending bulks, or a signer that went
on with direct calls and never retired it. The other kinds name their side. A stale Place, Take or TakeAndRest only
runs late, and a stale Batch rests each order on the side signed (a batch modify carries each sub-order's side),
settling first what it replaces, as a Cancel does. A stale Cancel cancels the order in the position now, an FTM leg
included, and a stale Claim claims it. The signer avoids the issue:

- Sign with a short deadline: minutes, not days. A bulk past its deadline never runs, and the signer keeps no record of
  it.
- Sign a pool Modify only for an order whose position no one else can rest in before the deadline. Never sign one for
  an FTM leg's position (amend pairs through the strategy, `amendPair`, which checks the leg's side and tick first);
  for any other order of a clone that reuses positions, sign an amend as a Cancel and a Place of the same position in
  one bulk. A stale
  pair cancels whatever is in the position and rests the order signed, on its own side. The pair costs a delegate's
  relayed amend about 7,800 more (receipt gas, 62,219 against 54,459, on an earlier build of the core).
- The same holds inside a `Stream` operation: its MODIFY, CANCEL and CLAIM ops name a position only, as the typed kinds
  do (sign a CANCEL and a PLACE of the position, after any TAKE ops, for an amend). A header word that is the key K
  names whatever version is current when the bulk runs; a C pins its version (a PLACE or MODIFY under a C no longer
  current reverts MarketFrozen), so a signer who means one version signs its C.
- A signer that drops a signed bulk, or loses track of what it signed (a client restarted without its state), calls
  `invalidateNonces` with a nonce well past any it may have handed out. A delegate sends that call itself and pays its
  gas: a relay of an empty bulk reverts `EmptyBulk`.

## FlipStrategy: Flip to Make pairs, just in time

A Flip to Make (FTM) pair is two orders of a Broker clone that has a FlipStrategy, linked as one entity: a bid leg and
an ask leg, each the other's flip-to order, the bid below the ask (`bidTick < askTick`). When a leg fills, its fill is
flipped into the other leg, sell high, buy low, and it compounds: a filled bid's base goes, all of it, into the ask leg,
and a filled ask's quote proceeds, all of them, into the bid leg, as the largest bid they escrow at the bid's tick. A
pair hosted with both legs funded (a bid at 1500 and an ask at 2000, say) flips into a leg that already rests: the
flip adds to it. A pair hosted with one leg funded rests its other leg the first time it flips. One strategy hosts any
number of pairs, on any markets its seat allows, the clone's book account their common inventory: the factory makes at
most one per clone (`StrategyExists`; `strategyOf(broker)`), and an owner with several strategies has several clones
(`factory.createWith` makes a clone and its strategy in one transaction).

The owner's entries (they run whether or not the policy is enabled). `setPolicy` is the owner's alone; the four pair
entries (`hostPairs`, `amendPair`, `cancelPairs`, `relocatePair`) are also an **operator's**: any delegate of the clone,
within its own seat there (see "Operators" below).

- **`hostPairs(c, pairs, flags)`** hosts pairs in the market's current version (`c` its current C), in one call: each
  44 bytes, packed: `bidPos u32 | bidTick u32 | bidAmount u112 | askPos u32 | askTick u32 | askAmount u112`, amounts in
  base wei (a bid escrows its quote at its tick). Each funded leg is placed through the clone (`flags`: AUTO, 0x04, to
  take what the account lacks from the owner's wallet, bounded by the owner's allowance to the clone; probes in bits
  4-7); a leg of amount 0 is reserved, linked and not placed. A leg that lands
  past its position (its probes) is linked where it landed, never in the other leg's position (the probe rule under
  "Re-create"). Ids are given in order from `nextPairId()`, from 0, one strategy's across every market and version,
  below 2^32 - 1 (`TooManyPairs`); each pair logs `PairSet(pairId, pair)`. `BadPair`: a bid tick not below
  the ask tick, a tick that is not a maker tick of the market, both legs at one position, nothing in either leg;
  `BadPairs`: not whole 44-byte pairs, or none. Later calls add pairs: once hosted, each pair is its own. Three pairs
  or more, with no probes and `flags` 0 or AUTO, go to the clone as Stream operations ("Streams": the book's
  multicall, at most 64 legs a stream, more as several): one book call for their legs, the escrow settled once a
  token, so the book logs one `Ops` event for the legs instead of a `Placed` each, and each pair's `PairSet` follows
  it. Fewer pairs, or probes (a probing place's landing position is its return, which a stream does not give), go leg
  by leg. Against leg by leg (receipt gas), a stream saves 7,119 on three pairs and 57,729 on ten (201,456 with AUTO,
  one pull a token instead of one a leg); one or two pairs pay 275 to 429 for the threshold's check.
- **`amendPair(c, pairId, bidTick, bidAmount, askTick, askAmount, flags)`** first flips what is pending in the pair,
  whatever `minEligibleFilled` (an amend must not settle a leg's fills out of the pair), then sets each leg: a leg that
  rests is modified (amount 0 keeps its open amount, at the new tick), one that does not rests the amount given (0: it
  stays empty, at the new tick). `PairSet` logs the pair as it is after.
- **`cancelPairs(c, pairIds, settlement)`** cancels each pair, both legs together, always: what rests and what filled,
  as the clone's `cancel` settles them, to the clone's book account (`Internal`) or the owner's wallet
  (`OwnerWallet`); the pair ends (`PairCancelled(pairId, pair)`, the word of the version it was cancelled in) and no
  flip re-creates it. `c` may be any version's C, so a pair of an older version is cancelled there; a pair a flip has
  moved since into the market's current version (anyone's flip, a taker's FLIPS hop included) is followed and
  cancelled there, so a list read before a fee or share change still pulls every pair. An id live in neither (never
  hosted, cancelled already, or under a word that only carries a version's tag) is skipped, not a revert: one id cannot
  hold the others back. Under `Internal`, three pairs or more are cancelled as Stream operations: the book logs one
  `Ops` event for their legs instead of a `Cancelled` each, and each pair's `PairCancelled` follows it (three pairs
  6,996 less, ten 57,478 less; one or two 378 to 619 more); `OwnerWallet` goes leg by leg, a stream paying only the
  account. Named by the market's current C, a pair still in an older version (no flip has moved it yet)
is live in neither as well and skipped: cancel it with its own version's C, the word its `PairSet` logged. It returns
how many pairs it cancelled: a client compares that with the ids it sent.
- **`relocatePair(c, pairId, bidPos, askPos, probes)`**, for a pair whose positions others hold past its probes (below,
  "Re-create"), `c` the pair's version's C. A pair of the current version: its empty legs take the new positions (a leg
  that rests or filled keeps its own; `BadPair` when both would share one), then its pending fills flip, whatever
  `minEligibleFilled`, in the same call, so nothing can take the new positions in between; `PairSet` logs the new
  positions, then the flip logs as any. A pair of an older version moves into the current one now, fills or not, as a
  flip naming its tag would, both legs resting at the new positions (its positions in the current version are all
  new, so a squat there would otherwise hold its move back for good).
- **`setPolicy(policy)`**: `enabled` (false stops every flip, `FlipDisabled`) and `minEligibleFilled`.

**Operators.** The clone's seats are the one ledger of who may act for the owner: the strategy keeps no permission
state of its own (no list, no flag, no operator address). A pair entry from anyone but the owner reads the caller's seat
on the clone at that call and runs only when it is seated and unexpired (`delegateOf`'s `active` stays true past the
expiry, so the expiry is compared), grants the actions the entry uses, and covers the market (`allMarkets`, or
`marketAllowed` in its generation), and only while the clone is not paused (`paused()`) and the strategy's own seat
there is seated and unexpired; otherwise `NotOperator`:

| entry | the seat's actions |
| --- | --- |
| `hostPairs` | PLACE |
| `cancelPairs` | CANCEL (a cancel settles the leg's fills too) |
| `amendPair`, `relocatePair` | PLACE, MODIFY, CANCEL and CLAIM (they flip a pair's fills first, and a move cancels) |

An operator can so do through the strategy what its seat lets it do on the clone directly, with the pair's bookkeeping
besides: revoking, expiring, rescoping or pausing the seat (or the clone) applies at once, with nothing to undo in the
strategy. The strategy reads the clone's pause and its own seat itself and does not leave them to the clone's refusal
of its call: an entry that reaches no call of the clone (`amendPair` re-ticking an empty leg, `relocatePair` moving
one, `cancelPairs` ending a pair with no live leg) stops with the rest. Under a pause an operator's entry is
`NotOperator` here, where a delegate's call on the clone is `Paused`. Its OwnerWallet cancels pay the owner, as
anyone's. A pull through the strategy (AUTO) is bounded as a pull on the clone is, by the owner's allowance to the
clone and nothing else: an operator draws through the strategy what it could draw on the clone itself (the clone logs
the pull as the strategy's, `Deposited(strategy, token, amount)`), and with an allowance of 0 everyone, operators
included, works from the clone's book account. A UI's session key is such a delegate: the owner seats it in one
transaction, `ownerSeries([addDelegate(key, ...), allowMarket(key, ...)])`, and the key then calls the strategy itself
(it pays its gas: the strategy has no
relayed entry). Every delegate seated with these actions is an operator, a trading bot's key included: the Broker's six
action bits cannot tell "trade" from "manage pairs" (a seventh is BadActions), and such a delegate could cancel or
replace the legs on the clone directly anyway. The seat is read raw (`ViewCall`, docs/ASSEMBLY.md): the owner reads no
seat (+1 to +2 gas on its entries) and a flip none (unchanged); an operator's call costs about 8.5k more than the owner's
(its seat on the clone, the clone's pause and the strategy's seat), about 11.6k on a market allowlist, with AUTO or
without.

`flip(c, order, restPos, probes)` is anyone's call, `c` the market's current C, `order` the pair's id (bits 0-31) | its
version's tag (bits 206-255, when the pair lives in an older version: below; 0 for `c`'s), `restPos` not read
(OloRouter's FLIPS hop carries the pair's id in its `pos` field, and the version's tag). The flip is made just in time
by whoever wants a leg: a taker's swap through OloRouter runs the flip and then takes, in one transaction
(OLO_ROUTER.md, FLIPS hops), so the taker pays the flip's gas. The strategy has no payable entry (a plain transfer
reverts). Until then a fill waits as its leg's unclaimed fill; clients show it as the other leg's JIT size (the SDK's
JIT orders).

- **The book account alone.** A flip claims a leg's fills into the clone's book account (`Settlement.Internal`) and
  adds them to the other leg from that account: a modify of the leg where it rests (`claimToAmendRest`, the claim and the
  book's `modify` in one call to the clone; the modify pays the leg's own fills too and moves only the escrow's
  difference; `amend` alone when the same flip's other modify already paid them), a place where it does not
  (`claimToPlace`, the claim and the place in one call). It sends no AUTO, so the owner's wallet is never asked: a flip needs no
  allowance and spends none. A filled bid's base is the ask's escrow exactly; a filled ask's proceeds
  are sized into the bid by the book's own rounding: the largest bid `n` with `quoteUp(n, bidTick)` at most the
  proceeds plus what the bid's open part escrows (`quoteDown(open, bidTick)`: a modify refunds that and escrows the new
  amount), stored as the book stores it (toUnits). What is left (the maker's part of the fee, the claim's rounding and
  less than one stored unit of the bid) stays in the account, free; the owner withdraws it.
- **Both legs filled.** A leg that a flip modifies pays all its fills, so the flip flips them too: a bid's base goes into
  the ask (the claim of the bid, then the ask's modify, which pays the ask's fills), then the ask's proceeds into the
  bid. One call, `Flipped` logged once per leg grown.
- **Re-create.** A leg's position holds the leg only when the clone's order there is on the leg's side, at its tick, in
  a position bound to this pair: the strategy records, per version and position, the pair whose leg it last rested there
  (`legPairOf(c, pos)`), wherever it rests one (hosting, amending, a flip, a move). Anything else (no order, someone's
  order, the clone's order on the other side or at another tick, the clone's order in a position where another pair's
  leg, or none, last landed) leaves the leg empty, and the pair's next flip into it rests it again: a leg the owner
  cancelled through the clone (not `cancelPairs`) is re-created by the other leg's next flip. The record names a
  position, not an order: see "Known issue: a leg is bound by its position, not by its order" below. So
  two pairs never share an order, even two of one side and tick: a leg probed into a position another pair had reserved
  is the prober's from then on, and that pair's leg rests elsewhere when it next flips. Only `cancelPairs` ends a pair.
  A position someone else took is probed past (`probes`, at most 15, `BadProbes`; without them the place reverts
  `SlotBusy` and a FLIPS hop skips the flip), and the pair is linked where the leg landed (`PairSet`). A leg never lands
  in its pair's other leg's position (both legs in one position would flip in place, the position's side changing under
  an owner's direct amend): when the other leg's position is within the probes (1 to `probes` past the leg's) and the
  leg's own position is busy, the probes start past the other leg's (as many positions as asked, the positions between
  skipped: one place tries one range), so a squatter needs as many orders as with the other leg out of reach; a free
  position takes the leg in place. Positions are
  anyone's once free: a client hosts a pair's legs in positions of its own and leaves room for a leg probed past a busy
  one. A pair whose positions others hold past its probes (sixteen orders) stops flipping, `SlotBusy`, until the owner
  moves its empty legs with `relocatePair`; nothing is lost meanwhile, the fills waiting in their leg.
- **Nothing to flip is not an error.** No pair (never hosted, cancelled, or not of the version the call names), no fill,
  or a fill below
  `minEligibleFilled` of a leg still open: `flip` changes nothing and returns 0. `minEligibleFilled` holds only while a
  leg is open: a fully filled leg fills no further, so its last fill flips whatever its size. A fill too small to rest
  on the other side, or to add a stored unit to it (the other leg's `minQuote`, or its q: an ask of 10^24 wei stores in
  units of 10^15), is no flip either: while its leg is open it waits for more; with nothing open it is claimed into the
  account (the pair lives on, that leg empty). The other leg is resized only to an amount the book rests (worth its
  `minQuote`): an ask filled whole, or one with dust open, that a small bid fill would leave below the minimum is not
  modified (its own fills still flip into the bid, its modify paying the bid's small fill into the account). So a flip
  never reverts on a size, and a dust sale into a leg cannot hold its pair's flip back. Every other failure reverts with the
  pair as it was: `FlipDisabled`, `BadProbes`, `UnknownMarket` (a word that is not the market's current C: an older
  version's, after a fee or share change since the caller read it, a key, or no market's), and the clone's and the
  book's own (paused, the seat expired, its actions or markets, every probe busy).
- **The return.** `rest` is OloRouter's word: `REST_KNOWN` (bit 32) | `REST_BID` (bit 33) when the leg is a bid | the
  position of the leg the flip grew (the bid when both grew), or 0 when nothing flipped; `stored` the base wei that leg
  holds once stored, in the market's current version. OloRouter writes the position into a FLIPS hop's entry only when
  the leg is on the side the hop
  takes: a sell's entry names the bid leg, so a flip that grew the ask leaves it as named, where the bid leg still rests.
  A stale taker whose flip finds the pair already flipped still finds the leg where its list names it: a pair's legs do
  not move unless a probe moved them.
- **What a flip costs its caller** (receipt gas, `GasBenchFlipStrategy` and `GasBenchBrokerSteadyState`, a full fill
  of an ask of 1e6 at T flipped by a direct call; OLO_ROUTER.md for a router's FLIPS hop): into the bid leg that rests,
  85,542 (the claim and the leg's modify, a second order word written, the pair's word and the record of each leg read);
  into an empty bid leg, 119,879 the first time, in a never-written position and a never-written word of the record
  (the claim and the place in one call to the clone, the record written); in the steady state, the legs side by side
  and the leg resting again in its own position, 80,726. The record (which pair rested each leg, "Re-create") holds
  eight positions to a word: a read of about 2,100 per leg (one for two legs side by side), a write of about 22,100
  where a leg first rests in a word never written, 2,900 in one already written, nothing when it rests again where it
  was. Hosting writes one storage word per two pairs (their positions and ticks) and the record of each leg it rests,
  besides the legs' orders: one two-sided pair from the book account into never-written positions, 180,970; ten in one
  call, 895,010 (about 89,500 a pair). A strategy's clone (`create`) is 126,409, its policy 31,703; `cancelPairs` of
  one pair, both legs to the account, 88,926 (the market's current C read once a call, the word's key checked);
  `relocatePair` of a pair whose ask filled, its empty bid moved to a never-written position and rested there, 131,736.
  The first flip into a book account of 0 writes that balance first (about 17,100 more, once). A pair's move out of an
  older version (below) costs a router's FLIPS hop about 142,300 over the take: both legs cancelled there and placed in
  the current version, here in never-written positions and words of the record; once per pair per version change.
- **Rounding, per flip.** Each flip settles a leg's fills and escrows the other leg, each rounded to the quote token's
  unit against the owner, as the book rounds every settle and escrow: a filled ask's quote and the maker's fee part
  down, a bid's escrow up. A fill flipped in n pieces rounds n times: `minEligibleFilled` bounds the pieces (about a
  leg's size over it, plus the last fill). Size it in the quote token too (a hundred of its units of a piece, say): it
  matters on a quote token of few decimals.
- **`Flipped(caller, pairId, leg)`** logs each leg a flip grew (an ask modified only to pay its own fills, the bid's
  base adding no stored unit, is not logged): its tick (bits 0-25), a bid (26), the base wei it holds
  once stored (27-138), its position (144-175), the market's id (176-207), the version it rests in (208-223: the
  market's current one) and the version its fills were in (224-239: the same, or the older one a moved pair came from).
  **`PairSet(pairId,
  pair)`** logs a pair hosted, amended, relocated or moved and **`PairCancelled(pairId, pair)`** one cancelled: `bidPos` 0-31 | `askPos`
  32-63 | `bidTick` 64-89 | `askTick` 90-115 | the market's id 176-207 | its version 208-223.
- **The pair's version, and its move.** A pair lives in the version it was hosted in: positions are each version's own
  (its C hashes into its orders' slots), and the book modifies and places only in the current version. After a fee or
  share change its legs rest on in the older version and fill there (at that version's fee and share), and a flip moves
  the pair forward: `flip(c, order, ...)` with `c` the current C and `order` the pair's id | its version's tag << 206
  (the tag its C's bits 174-223; an order id's tag, as the book's `cancel` and `claim` take it). With a fill to flip
  (eligible as above), both legs are cancelled in the older version into the clone's book account, fills and all, and
  rest again in the current version at their positions (or past a busy one, `probes`) and ticks: the ask with its open
  base and the bid's fills when they add a stored unit (else its open base: past 2^30 units a larger amount can store
  less, and the bid's fills stay in the account), the bid as the largest its open part's escrow (rounded down) and the
  ask's proceeds buy. A leg too small to rest stays empty, what it would hold left in the account. `PairSet` logs the
  pair in the current version and `Flipped` each leg grown, its stored amount above its open one before the move (bits
  224-239 the older version); the return names the leg the other's fills went into, where it now rests, grown or not
  (a FLIPS hop's entry follows it); `pairOf` with the older C reads it as no longer
  live. With nothing to flip it stays where it is, its legs filling there, and returns 0; a tag no version of the market
  has, or a version not older than `c`'s, names no pair. The move needs the seat's cancel action besides place, amend
  and claim (a seat without it reverts the move: a FLIPS hop skips it). Named by its own older C the flip is
  `UnknownMarket` (the legs rest in the current version only, where a caller's list looks), and by its id alone it is
  the current version's pair of that id, none. The owner may also cancel an older version's pair (`cancelPairs` with the
  older C, which follows a pair moved since) and host again; amending works on the current version's pairs (a pair
  moves forward at its next flip, or at the owner's `relocatePair`). A pair keyed by its version's exact word:
  `pairOf` and `cancelPairs` take each version's own C (from its `MarketListed` or `MarketConfigSet`), never a word
  rebuilt by patching the version field into another version's C, which names no pair. A word whose bits outside the
  tag (174-223) are not the market's (another token id, spacing, minQuote, the proprietary bit or id) is
  `UnknownMarket` in `pairOf`, `legPairOf`, `cancelPairs` and `relocatePair`: the pairs and the record are keyed by C
  XOR a small index, so such a word would otherwise read another pair.

A pair's legs are orders of the clone, so the owner, another delegate or a stray bulk could touch them through the clone
too: amend and cancel pairs through the strategy (a leg moved through the clone to another tick is no leg of its pair;
the pair's next flip rests it again at the pair's tick). Keep every other order on another clone or the owner's wallet.
Seat the strategy with the actions it uses (place, amend, cancel and claim: `1 | 2 | 4 | 8`) and a long expiry: an
expired seat or a paused clone stops every flip, and the pending flips stop showing as liquidity.

**Known issue: a leg is bound by its position, not by its order.** The book gives an order no identity beyond its
version and position, so the strategy's record (`legPairOf`) names a position, and the position stays bound to the pair
once the leg there is gone: a leg that filled whole and flipped (its position frees at the claim), or one cancelled or
claimed through the clone. The pair's word still names that position too. An order of the clone that rests there
later, on the leg's side and at the leg's tick, placed on the clone and not through the strategy (the owner's, another
delegate's, a relayed bulk's), is the pair's leg from then on, whatever it was meant for: anyone's flip claims its fills
and adds them to the pair's other leg, the other leg's fills compound into it, `amendPair` moves it and `cancelPairs`
cancels it. For example, a pair's bid of 1 LOT in position 10 fills and flips into the pair's ask. The owner then rests
a plain bid of 3 LOT at the same tick on the clone, and it lands in position 10. When it fills, the next flip, anyone's
call, rests its 3 LOT of base for sale in the pair's ask (4 LOT now) instead of leaving them in the account. Nothing
leaves the clone, and the pair trades that order at its own ticks (it sells above where it bought), but the owner never
put it in the pair. An order there on the other side or at another tick is not the leg (the position is busy, and the
pair's next flip into that leg rests it past it, `probes`), and no one else's order ever is: only the clone's own. The
owner avoids the issue:

- Keep every other order off a clone that has a strategy (another clone, or the owner's wallet), as above: every order
  of the clone in a position a pair names is then that pair's leg.
- Failing that, rest no plain order in a position a live pair names (`pairOf`'s `bidPos` and `askPos`, an empty leg's
  included; `PairSet` logs them), on that leg's side at its tick least of all. A client that picks the positions of a
  clone's plain orders skips those.

The strategy's owner is its Broker clone's owner, fixed in the strategy's code: the pairs and the inventory the flips
trade have one owner, and there is no transfer. The policy is one struct, read with `policy()`: `enabled` and
`minEligibleFilled`, stored with the broker and the next pair id in one word (a second word only while
`minEligibleFilled` is set). A pair is read with `pairOf(c, pairId)`, and the pair whose leg last landed in a position
with `legPairOf(c, pos)` (a client reading the legs as the strategy does checks it: a leg is the clone's order at its
position, on its side, at its tick, in a position bound to its pair).

`flip` and the owner's entries are locked against reentry, and the clone's checks run on the strategy as its delegate.
The caller of `flip` is not a delegate: it cannot place, claim, withdraw or name a recipient through the strategy, and
nothing is sent to it.

## AUTO or not

AUTO decides only where the shortfall comes from; the operation's own words decide how much it pays.

- With AUTO the book takes what it can from the Broker-keyed account and asks the owner's wallet for the
  rest; without it the account alone pays, and a short account reverts the whole call, nothing moved.
  Send AUTO whenever the wallet may be needed; leave it off when the account covers
  the operation: the book takes its reentrancy lock only for a call with a settle flag, so an AUTO
  operation the account covers costs a few hundred gas more than the same one without it.
- What may come from the wallet is bounded by the owner's allowance to the clone (0 keeps every
  operation to the account), the one bound for the owner's own calls and every delegate's.
- A take fills only the orders its list names, at their own ticks, so what it pays is bounded by its
  amount and its list: a sell pays at most its base amount and a quote-mode buy at most its quote
  budget. A base-mode buy pays at most its amount at the list's worst tick, fee included; if another
  transaction fills an order first, the take moves on to later entries. Bound it tighter with quote
  mode, FOK or a shorter list.
- A batch replace or modify releases escrow and posts new escrow in one step. If the old order fills
  meanwhile, it releases less and the new escrow needs more: send it with AUTO, or keep a working
  balance in the book.

There is no bound on how many orders a take list fills beyond the book's own; the broker walks none
of them.

## Downstream

What an SDK, a UI or an indexer built on these contracts reads, signs and shows.

- The spender for allowances is the clone, not the book. That allowance is the only aggregate limit
  on pulls from the owner's wallet, shared by every delegate. A finite allowance decreases by each
  pull; an allowance of `type(uint256).max` does not.
- Read free balance with `book.balanceOf(tokenId, clone)`.
- Read orders with `book.orderOf` / `book.batchOf`. `makerShareOf` returns `(makerBps, listed, active)`.
- There is no cap in the clone, per delegate or in all. What a delegate may pull is what the owner's allowance to the
  clone still allows: read `token.allowance(owner, clone)` and show it as the budget every paying delegate shares with
  the owner. There is no clone deposit line for trading tokens.
- A bulk has one settlement flag. OwnerWallet pays each claim and cancel release before the next
  operation, so a later place cannot reuse that release. It can use free balance that was already
  in the book, or pull again. A pull spends the allowance, a delegate's as the owner's own. A replace
  or a batch modify does not pay released escrow out under that flag.
- The clone logs no event of its own for an OwnerWallet release. A claim's
  or a cancel's is the book's `Claimed` and `Cancelled` (maker: the clone) and the token's `Transfer`
  from the book to the owner; a batch cancel's or claim's is the book's `BatchUpdated` (maker: the
  clone) and the token's `Transfer` from the book to the owner. Read balances from the chain, as for every book account.
- A place word with flag bit 0 set reverts `BadFlags` (the book's rule); bit 1 (WALLET) and bit 3
  (CALLBACK) revert `SettleFlagRejected`, and bit 2 (AUTO) is the caller's. The broker adds CALLBACK
  beside a caller's AUTO and rewrites nothing else.
- A signed bulk carries a `deadline` (`relayBulk` takes it); `invalidateNonces(next)` retires a signer's
  outstanding relayed bulks before then. Default a short deadline, minutes: a signed Modify that lands late
  moves whatever order is in its position, the opposite side included, so on an FTM clone sign an amend as a
  Cancel and a Place in one bulk (see "Known issue: a signed Modify names a position, not an order"). A seat
  renewed with `updateDelegate` resumes its pending bulks (see "Signed bulks"): show them when the owner
  renews. Sign only operations the client built and showed decoded: the wallet shows `ops` as the stream's bytes.
- A clone's whole surface is `IBroker`, `listOpenAndRun` included.
- Turning on a FlipStrategy makes a clone of its own (one strategy per clone; see "FlipStrategy"): host its pairs
  through the strategy (`hostPairs`), amend and cancel them there, both legs together (`cancelPairs`), and keep other
  orders off that clone: a plain order of the clone in a position a live pair names, on that leg's side at its tick, is
  taken for the pair's leg (see "Known issue: a leg is bound by its position, not by its order"). A UI's session key
  manages the pairs as an operator: seat it on the clone with PLACE, MODIFY, CANCEL and CLAIM, a short expiry and the
  markets it may touch, all in one `ownerSeries`; revoking the seat ends it. Its AUTO draws on the owner's allowance to
  the clone, as its own call on the clone would. Check a key's call before sending it as the strategy does
  (`NotOperator`: its seat, actions and market, the clone's pause and the strategy's own seat). Show an FTM pair's
  pending flip as liquidity on its other leg (the leg's open amount plus what
  the flip would add), and take it through OloRouter's FLIPS hops (the pair's id in the flip's position field), naming
  only a strategy the book's FlipStrategyFactory made (`strategyOf(broker)`; OLO_ROUTER.md).
- Default an FTM policy's `minEligibleFilled` to a part of its legs' size (a tenth, say), not 0: with 0 each small fill
  flips on its own and each flip rounds against the owner ("Rounding, per flip"). Size it in the quote token too (a
  hundred of its units of a piece, say). It matters on a quote token of few decimals (a 2-decimal token's unit is a
  cent), little on USDC's 6.
- Any trading action lets a delegate move what it can reach (see "Exposure and emergencies"). Show that
  when a user grants one, and default a browser or agent key to a short expiry and a bounded allowance,
  never the maximum: the allowance is the one budget, shared by every delegate that pays ("Exposure and
  emergencies"). Offer a separate clone for a key that needs a budget of its own. Seat a scoped key with
  `allMarkets` off and only the actions it needs, then allow its markets, so no transaction leaves it
  wider than meant.
- To lower the allowance while a delegate is seated, approve 0 first (or pause), then the new amount:
  an allowance lowered in one step can be spent before the change and again after it (see "Exposure and
  emergencies", Allowance).
- There is no per-item destination, and the book's `multicall` runs only as a bulk's Stream operation (above: no
  DEPOSIT, WITHDRAW, or caller's settle flag but AUTO). A bulk is an op stream of at most 64 operations (`runBulk`,
  `relayBulk`, `listOpenAndRun`), each packed after the one before with no padding: a header byte (the `OpKind` in bits
  0-6; bit 7, SAME_KEY, when the key is the operation before's), the market key K unless SAME_KEY, the params word, a
  `Batch`'s two amount words, a take's list after its length in 3 bytes. A place is 65 bytes, 33 after a place on the
  same key (an ABI array of structs would take 256), so a bulk costs less call data everywhere (16 gas a nonzero byte on
  BSC, the same as L2 gas on Base and Arbitrum, and less L1 data there). An explorer shows the stream as hex: decode it
  with the client's packer. `BadOps` refuses a header with no kind, a first operation with no key (SAME_KEY, or a key of
  0) and an operation cut short. `Batch` is `manageBatchSubs`. Deposit and withdraw are `depositToBook` and `withdraw`,
  and they are owner-only.
- A trading word that may draw on the owner's wallet carries AUTO; without it the clone's account
  alone pays. There is no pull amount to size. See "AUTO or not".
- A flip's caller pays its gas, and the clone's book account pays the rest's escrow (the claim credited it).
- FlipStrategy's `hostPairs` of three pairs or more (no probes) and `cancelPairs` of three or more under `Internal`
  run as the clone's Stream operations: their legs are in the book's one `Ops` event of the stream (its PLACE and
  CANCEL ops, maker the clone, in the order the pairs were given, a pair's bid before its ask), not in `Placed` or
  `Cancelled` events, and each pair's `PairSet` or `PairCancelled` follows that `Ops` event in the same transaction.
  An indexer reads a hosted leg's order from the `Ops` op at the pair's position, or from `PairSet` and the book's
  state; fewer pairs, probes and `OwnerWallet` log leg by leg (`Placed`, `Cancelled`).
- On a proprietary market the policy must admit the clone. Admitting the owner wallet does not.
  Bit 170 is part of K. A resting clone order can still be filled after the policy stops
  admitting the clone; cancel and claim still run. `listOpenAndRun` lists an open market.
- ABIs: `docs/abi/`. Interfaces: `src/broker/IBroker.sol`, `src/broker/IBrokerModule.sol`,
  `src/hosting/IFlipStrategy.sol`.
- Action bits: place 1 (a batch post too), amend 2, cancel 4, claim 8, take 16, take-and-rest 32. A batch
  replace or modify needs place and amend both: the book rests a new order at an empty index of either (a
  replace of an empty index is a post; a modify rests every index its mask names), so an amend-only seat
  cannot open orders through a batch. All six are 63. Only factory initialization reads `actions` 0 as all six
  (`DelegateInit.actions`, and a module's `ModuleSetup.actions`); `addDelegate` and `updateDelegate`
  take the bits as given, so pass 63 there for all six (0 reverts `BadActions`). They, the ten-seat
  limit and the 64-operation bulk limit have no getters (each getter is one more dispatcher comparison
  on every call); `activeDelegates()` gives the seats, its length their count.
- Order namespaces, where two delegates on one market must not share orders, are not supported.

## Migration

Deploy a new `BrokerFactory` against the current book. Owners who used an older clone withdraw on
that clone, approve the new clone, and trade. Nothing here moves those funds. Existing clones keep
their implementation: this source does not upgrade a clone that is already deployed.

### Moving to a new clone

A clone's implementation is fixed in its code, so an owner who wants a newer Broker moves to a new clone. Every
step below is an owner call. No contract moves a position from one clone to another: an order on the book is the
clone's, at its position, and it can only be released and placed again.

1. **Close the old clone, in one transaction.** Use `ownerSeries` on the old clone:
   - `runBulk(OwnerWallet, ...)` with a Cancel of every live order and every Flip to Make leg (`pairOf` names a pair's
     legs). A cancel releases what the order holds, its fills included, to the owner's wallet, and a Stream can't
     release to the wallet, so these are typed Cancel operations, each with its own key.
   - `withdraw(token, amount)` for each token with a book balance. A clone of an earlier implementation may have
     no "whole balance" amount ("ABI and storage"), so read `balanceOf(tokenId, clone)` on the book first. Pause
     first if a delegate might trade between that read and the transaction.
   - `setPaused(true)`, which also stops the clone's FlipStrategy (a delegate), and `revokeDelegate` for each seat.
   - `rescueToken` for any token sent to the clone's own address.

   A FlipStrategy's records of the cancelled pairs stay behind. With the clone paused, no flip can act on them.
2. **Revoke the approvals.** Call `approve(oldClone, 0)` on each token: one transaction a token, or one batch for a
   wallet that batches calls.
3. **Make the new clone.** Read `cloneAddress(owner, owner, salt)`, approve each token to that address (bounded
   amounts: "Exposure and emergencies"), then call `createWithAt(delegates, modules, salt)` with the FlipStrategy's
   `ModuleSetup` and the seats. Without batching, that is a transaction per approval and one for the creation; with
   batching, one confirmation. A clone of this source can be emptied in one transaction later, with a withdrawal of
   `type(uint256).max` per token and no balance read.
4. **Place the orders again.** Use one `runBulk` with AUTO, which pulls from the wallet, for the plain orders, and the
   new strategy's `hostPairs` for the Flip to Make pairs: one transaction each, or one batch.

Without batching, this is 4 + 2 x (number of tokens) transactions: one close, a revoke and an approval per token, the
creation, and the two placements (3 + 2 x tokens with no Flip to Make pairs). A wallet that batches calls (EIP-5792)
needs two confirmations. The first is one batch: the close, the revokes, the approvals, the creation and the plain
orders' bulk, each call encoded ahead because the new clone's address is known. The second is `hostPairs`, because
the strategy's address is known only once the strategy exists.

What does not carry over:
- **Queue priority.** Orders placed again join the back of each price level, under new order ids.
- **Pair ids and fills.** Flip to Make pair ids and their history stay on the old strategy. A leg's fills not yet
  flipped are paid out by the cancel, so pairs are hosted again at their current sizes.
- **Seats and signatures.** Delegates' seats, market allowlists and relay nonces stay with the old clone. Session keys
  are seated again. A relayed bulk signed for the old clone stays void on the new one: the clone is the EIP-712
  `verifyingContract`.
- **The clone address.** Bots, watchers and an indexer's per-clone history keep the old address. An indexer sees the
  new clone as a new Broker.

### ABI and storage

This document, `docs/abi/` and `src/` describe this source's contracts. A clone is an EIP-1167 proxy: its
implementation's address is in its code, so a clone keeps the implementation of the factory that made it, with that
implementation's ABI and storage layout, and no clone is upgraded (a newer implementation is a new clone: "Moving to a
new clone"). This source keeps no per-delegate cap; the owner's allowance is the one bound. An owner of a clone of an
earlier factory:

- Encodes each call with the Broker ABI of the clone's implementation and sends it to the clone's address, which passes
  it to the implementation. `setPaused`, `updateDelegate` and `allowMarket` take the same arguments in every
  implementation; an entry of this source, such as a bulk's Stream or Flip operation or `ownerSeries`, may be missing.
- Withdraws by amount: an earlier implementation may have no "whole balance" amount, so read `balanceOf(tokenId,
  clone)` on the book first ("Moving to a new clone").
- Seats a scoped delegate in steps. Earlier implementations' `addDelegate` seats every market and every action:
  `addDelegate(who, expiry)` (`0x7f184be2`), or `addDelegate(who, session, expiry)` (`0x3dc20ab3`) in the earliest.
  To seat a scoped delegate on such a clone:

  1. Read `paused()`. If it is false, `setPaused(true)`; if it is already true, leave it.
  2. `addDelegate`. A seat made while the clone is paused cannot act until the pause ends.
  3. `updateDelegate` and `allowMarket` to narrow it.
  4. `setPaused(false)` only if step 1 set the pause. A clone that was paused before stays paused, and its other
     delegates with it.

  Every delegate on that clone, a strategy included, waits while it is paused.
- Keeps the FlipStrategy it has: a FlipStrategyFactory makes strategies for its own BrokerFactory's clones only
  (`brokerFactory()`; `NotBrokerFactory` for another's). Its pairs move as orders do: cancelled there and hosted
  again on a new clone's strategy ("Moving to a new clone").

### Outside this repository

- **SDK and any UI**: pack the op stream (and decode it to show a bulk), call `runBulk`, `listOpenAndRun` and
  `relayBulk` with their arguments in the ABI's order, and sign `ops` as `bytes` (`keccak256` of the stream). A
  subgraph reads no bulk call, only the ABI file.
- **SDK and any UI** that sign bulks for a relayer: default the deadline to minutes, and on an FTM clone build an amend
  as a Cancel and a Place of the same position in one bulk, not a pool Modify (see "Known issue: a signed Modify names
  a position, not an order").
- **SDK and any UI** that place a plain order on a clone with a FlipStrategy: pick no position a live pair of that
  strategy names (`pairOf`'s `bidPos` and `askPos`, an empty leg's included), a position a flipped leg freed among them
  (see "Known issue: a leg is bound by its position, not by its order"); better, place it from another clone.
- **SDK and any UI**: set AUTO in the words that may draw on the wallet (there is no pull amount to size); call `amend`
  for a modify; seat with `addDelegate(who, allMarkets, actions, expiry)` (a session key's expiry is the client's
  choice; a scoped seat goes in with `allMarkets` false, then its markets); revoke an expired seat; compute a relayed
  bulk's digest off chain (see "Delegates"); read the action bits from these docs.
- **SDK and any UI** that move a nonce with `invalidateNonces` keep it at most 2^64 - 1.
- **SDK and any UI**: the owner's allowance to the clone is the one limit on pulls; the clone has no cap. Approve a
  bounded amount by default, not the maximum, while a delegate that pays is seated; show `token.allowance(owner,
  clone)` as the budget the owner and every such delegate share; offer a separate clone for a key that needs a budget
  of its own ("Exposure and emergencies"). An operator's AUTO through a FlipStrategy is bounded by the same allowance.
- **Subgraphs and indexers**: the reference indexer in this repo does not index Broker events. `DelegateAdded(who,
  seat)` carries the scope a seat starts with (its layout in `IBroker`), `DelegateUpdated` and `MarketPermission`
  change it afterwards, and `DelegateRetired(who, generation)` ends it; `Deposited` is a delegate's pull only. A clone
  of an earlier factory logs its own implementation's events: decode them with that implementation's ABI.
- **SDK and any UI**: build a hosted take's JIT legs as Flip operations ahead of the take, in the same bulk, rather
  than through the router; predict a new clone's address with `cloneAddress` and create it with `createAt` or
  `createWithAt`; empty a clone with `withdraw(token, type(uint256).max)`.
- **Subgraphs and indexers**: each BrokerFactory discovers its own clones. Index every BrokerFactory a deployment has
  used as a source of its own, or clones of an earlier factory are not discovered.
- The deployments JSON names the BrokerFactory and the FlipStrategyFactory (`ftm`, DEPLOY_OLO.md section 7), never a
  clone. A deployment of this source's factories makes new clones; clones of earlier factories keep their
  implementation until their owners move. The deployed factories' addresses are in the developer documentation
  ([Supported networks](https://docs.limitorder.org/resources/supported-networks)).
