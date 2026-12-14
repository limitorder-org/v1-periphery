# OloBook: events, encodings and the indexer specification

The chain keeps no book. It escrows, fills the orders a taker names and pays makers when they settle, and it logs every
change. Indexers rebuild the book from those logs: a subgraph, the SDK's reducer
(`v1-sdk`), the core's `test/OloReplay.t.sol` and this repo's `script/olo/OloIndexer.sol` (the devnet's
reference, which also keeps the history, what each maker is owed and the fee pots of 5). This document is what all of
them implement. It is normative: where an indexer and this document differ, one of them has a bug. Where this document
and the contract differ, the contract wins and this document has a bug.

Notation: bit ranges are inclusive and count from the least significant bit; byte layouts (`a u32 | b u8`) are
big-endian and packed, as `abi.encodePacked` writes them. `marketId` is a market's 32-bit id, K its key, C the config
word of one of its versions, `version` a version's 16-bit number and the **market key** `marketId << 16 | version`
(C's top 48 bits), the 48-bit name the events give a version (1.1). Amounts are unsigned integers: base wei unless
stated, quote wei for quote amounts. `ceil(a / b)` and `floor(a / b)` are integer division rounded up and down.
Identities are written with the version in them, (marketId, version, pos) for a pool position and (marketId, version,
maker, slot) for a batch slot; the on-chain ids (an order id, 1.4) are given beside them.

- **The grid.** A tick `t = d x 900,000 + j` (decade d in 0 .. 73, step j in 0 .. 899,999) is the price **P(t) =
  (100,000 + j) x 10^(d - 43)** quote wei per base wei: a 6-figure mantissa m = 100,000 + j times a power of ten. Every
  market shares the grid (the core's `src/libraries/PriceGrid.sol`).
- **Units.** An order stores `units x 10^q` base wei with `units < 2^30` and q the smallest such exponent (`toUnits`,
  1.2). q is the order's own, fixed when its amount is stored.
- **Per-order money** (exact integers: multiply by 10^(d - 43) when d >= 43, else divide by 10^(43 - d) last):
  `quoteDown(a, t) = floor(a x m x 10^(d - 43))`, `quoteUp(a, t)` the same rounded up, `feeDown(a, t, ppm) = floor(a x
  m x 10^(d - 43) x ppm / 10^6)`.

## 1. Identities

### 1.1 Markets, their key K and their versions

A market is listed once: the listing assigns its `marketId` (uint32, from 1, the listing order) and fixes its **key
K**: its tokens, its maker tick spacing, its minQuote and its id, for the market's whole life. Its fee and its maker
share belong to a **version** of the market: the market's config word **C = K | tag**, the tag (bits 174-223) holding
the share, the fee and the version's number, 1 at the listing and one more at each fee or share change (MarketConfigSet,
below). The book stores the market's current C under its id (`configOf(marketId)`, zero for an id never listed; the
registry word, 2). Every market call names the market by K; an entry that acts in a version names it by the tag its
params carry in bits 206-255 (3). MarketListed logs C at version 1, MarketConfigSet every later version's C.

| Bits | Field | Type | In | Notes |
| --- | --- | --- | --- | --- |
| 0-31 | baseId | uint32 | K | token registry id of the base token (1.3) |
| 32-63 | quoteId | uint32 | K | token registry id of the quote token |
| 64-73 | spacing | uint10 | K | the maker tick spacing: 1, 10, 100, 1000 for 6, 5, 4, 3 significant figures |
| 74-169 | minQuote | uint96 | K | the least a resting order is worth at its tick, quote wei (0: any order of one unit) |
| 170 | proprietary | bool | K | 1 for a market listed by `listMarketQuoteProprietary` (a lister's own, 1.1), else 0 |
| 171-173 | (zero) | | K | |
| 174-187 | makerBps | uint14 | tag | the makers' part of the fee their fills earn, bps, <= 10,000 |
| 188-207 | feePpm | uint20 | tag | taker fee, ppm of the quote amount, <= 1,000,000 |
| 208-223 | version | uint16 | tag | 1 at the listing, one more at each change, <= 65,535 |
| 224-255 | marketId | uint32 | K | the market's id, assigned by the listing |

- **K** = `C & ~(2^50 - 1 << 174)`: every bit but the tag's. A word whose bits 174-223 are zero is a K.
- **The tag** = `C >> 174`'s low 50 bits: makerBps | feePpm << 14 | version << 34. A word that carries a tag holds it in
  bits 206-255 (`(C >> 174) << 206`: makerBps 206-219, feePpm 220-239, version 240-255): the params of a take, a
  takeThenRest, a cancel, a claim, a modify and a batch operation other than a post, and an order id (1.4). The book
  forms the version's C as `k | (p >> 206) << 174` with no read.
- **The market key** = `C >> 208` = `marketId << 16 | version` (48 bits): topic 1 of Take and PoolWarmed, bits 176-223
  of the maker events' packed word, bits 144-191 of BatchUpdated's (4).

Examples, market 1 tBTC/tUSDC (ids 1 and 2, 200 ppm, spacing 1, minQuote 1e6, share 0): version 1
`0x000000010001000c8000000000000000000000003d0900010000000200000001`, its K
`0x00000001000000000000000000000000000000003d0900010000000200000001`, its listing parameters (C without its share,
version and id, 2) `0x000000000000000c8000000000000000000000003d0900010000000200000001`; version 2 after
`setMarketFee(1, 1200, 0)` `0x000000010002004b0000000000000000000000003d0900010000000200000001`; version 3 after
`setMarketMakerShare(1, 5000)` `0x000000010003004b04e2000000000000000000003d0900010000000200000001`, market key 65,539
(`0x10003`). Ids 2^32 - 2 and 2^32 - 1 at 77 ppm, 5 significant figures, minQuote 123,456,789, share 0, market 2 at
version 1: `0x0000000200010004d0000000000000000000001d6f34540afffffffffffffffe`.

Markets are listed by `listMarketQuote(base, quote, feePpm, sigFigs, minQuote, positionsToWarm)` (payable; uint24,
uint8, uint96, uint16), or, by a lister the owner allowed (`setProprietaryListingAllowed`), as a proprietary market by
`listMarketQuoteProprietary(base, quote, feePpm, sigFigs, minQuote, positionsToWarm, policy)`, whose C carries bit 170
and whose MarketListed is followed by ProprietaryMarketListed (the lister and the policy). Either stores `spacing = 10^(6 - sigFigs)` (`sigFigs = 6 - log10(spacing)`) and returns the
id. Refusals of `listMarketQuote`, in this order:

1. Locked (the book's lock is held);
2. BadListingFee: `msg.value != listingFeeCurrent()`;
3. BadMarketConfig: sigFigs outside 3 .. 6;
4. BadMarketConfig: feePpm above 1,000,000;
5. FeeTooLow: feePpm below the pair's floor (1.7);
6. the tokens, base then quote: BadMarketConfig for a new token without code, TokenRegistryFull for one that would
   take an id past 2^32 - 1;
7. BadMarketConfig: baseId == quoteId (base is quote);
8. MarketExists: the listing word of its listing parameters (the tokens, the fee, the spacing and minQuote) is
   nonzero (2).

The new market is at version 1, at the share its pair's defaults give (1.7), in its C.

One listing per set of listing parameters: the same pair at another fee, sigFigs or minQuote is another market, with
its own id. The listing word is written once: a market's fee changes neither free the parameters it was listed at nor
take the ones it moves to, so a listing at a fee a market moved to is a new market with a new id. Off-chain a market
is its id and a version its market key. A word with a listed market's K or tag but another id names no market (its
positions and slots hold nothing, and a place, rest or post with it reverts UnknownMarket: 3).

A decoder's structural check of a C: bits 171-173 zero (bit 170 is the proprietary flag), spacing in {1, 10, 100, 1000}, baseId and quoteId nonzero and
distinct, feePpm <= 1,000,000, makerBps <= 10,000, version >= 1, marketId >= 1. It is necessary, not sufficient: a C is a
version of a listed market iff its K is `configOf(marketId)`'s K and its tag is one the market's MarketListed or a
MarketConfigSet logged. `makerShareOf(word)` answers `(makerBps, listed, active)`, active meaning the version new
orders rest in: K or the current C (the share, true, true); an older version's C, or a tag no version of a listed key
has (0, true, false); a key no market has (0, false, false).

**Versions.** `setMarketFee(marketId, feePpm, positionsToWarm)` and `setMarketMakerShare(marketId, makerBps)` (the
owner's; uint256, uint24, uint64 and uint256, uint48) each make the market's next version in place: the fee's or the
share's field of the current C rewritten and the version one more, stored as the current C and logged
(`MarketConfigSet(marketId, version, C)`); the id, K and `marketCount` stay. Neither lists anything, takes value or
meets a floor. Refusals, in order (an argument past its type reverts in the ABI decoder first, with empty data):

- setMarketFee: NotOwner; Locked; BadMarketConfig (feePpm above 1,000,000); UnknownMarket (id 0 or above marketCount);
  NoChange (the current version's fee); FeeStepTooLarge (more than 10,000 ppm from it); TooManyVersions;
- setMarketMakerShare: NotOwner; Locked; MakerShareTooHigh (above 10,000); UnknownMarket; NoChange (the current
  version's share); TooManyVersions.

A value set back to an earlier one is a new, higher version, never the old one again. A fee and a share changed
together are two versions (share first, fee second, in one transaction: nobody rests in the version between, and the
fee's call warms the one that stays). A market has 65,535 versions at most: at 65,535 every change past NoChange and
FeeStepTooLarge is TooManyVersions (at one change a day, about 89 years). `setMarketFee` warms positions 0 .. n - 1
of the new version (no 512 bound: a caller bounds it by the gas of n fresh writes); `setMarketMakerShare` warms none;
`warmPool` warms the current version. Every position and slot of a new version starts cold (a first order there pays
a fresh write).

**An older version** (any version but the current one) keeps its orders: they fill at its fee, settle at its share,
cancel and claim; nothing rests in it again, new or in place. Per entry, with the version named (4.2's events name it
by the market key):

| Entry | Names the version by | Current | Older | A tag no version has | A key no market has |
| --- | --- | --- | --- | --- | --- |
| place, takeThenRest's rest, batch post | K only (a C: UnknownMarket) | rests there | cannot be named | (no tag) | UnknownMarket (a rest only when something rests) |
| take, takeThenRest's fills | the params' tag | fills at its fee | fills at its fee | fills nothing, logs nothing (FOK: FokNotFilled) | fills nothing |
| cancel, claim | the params' tag (the order id) | settles | settles at its fee and share | NoOrder | NoOrder |
| modify; batch replace | the params' tag | rests again | MarketFrozen | MarketFrozen (no tag too) | UnknownMarket |
| batch modify | the params' tag | settles, rests | MarketFrozen if the slot has a live sub-order, else NoOrder (checked first) | NoOrder (empty slot) | NoOrder |
| batch cancel, claim | the params' tag | settles | settles | NoOrder / NothingToClaim | NoOrder / NothingToClaim |
| multicall, a header K (no tag bits) | K | every op in the current version | unreachable (a CANCEL of an older order: NoOrder) | (a word without tag bits is K) | UnknownMarket at the switch, a CANCEL-only run too |
| multicall, a header C | that C | every op | CANCEL and CLAIM settle; the run's first PLACE or MODIFY MarketFrozen | first PLACE or MODIFY MarketFrozen; CANCEL NoOrder | first PLACE or MODIFY UnknownMarket |
| `orderOf`, `orderWord`, `batchOf` | a C | reads | reads | zero (K alone reads zero) | zero |

A batch replace naming the current version on a slot number used in an older version rests in the current version's
slot, empty there (a post), and leaves the older slot live beside it; a position number likewise holds a live order in
each version that rested one there.

### 1.2 Prices and amounts

- **Ticks.** Ticks run 1 .. 66,599,999 (`MAX_TICK`, below 2^26; tick 0 is never a price). P strictly increases with t,
  across decades too (P(899,999) = 999,999e-43, P(900,000) = 1,000,000e-43), so tick order is price order. One step is
  0.1 bp of the price at a decade's bottom, 0.01 bp at its top.
- **Maker ticks.** A maker rests only at `3,600,000 <= t <= 66,599,999` (`MIN_MAKER_TICK`: decade 4, P = 1e-34) with `t
  % spacing == 0`: place, modify, a multicall PLACE or MODIFY, every order a batch post, replace or modify rests, and
  the rest of a takeThenRest; else TickOutOfRange. 900,000 is a multiple of every spacing, so the maker ticks are the
  prices of sigFigs figures. A taker's entry ticks (3.1) are free: any u32, no spacing, no floor.
- **Display price** per whole token = P(t) x 10^(baseDecimals - quoteDecimals). BTC/USDC (8 and 6 decimals) at $100,000:
  P = 1,000, tick 36,900,000. ETH/USDC (18 and 6) at $2,500: P = 2.5e-9, tick 26,250,000.
- **Amounts.** Every amount an order or a take carries is below 2^112: base wei, or quote wei in a quote-mode take (3).
  An order stores `toUnits` of its amount:

  ```solidity
  units = amount; if (units < 1 << 30) return (0, units);
  while (units >= (1 << 30) * 1e4) { units /= 1e4; q += 4; }
  while (units >= 1 << 30) { units /= 10; ++q; }
  ```

  so `stored = units x 10^q`, q <= 25. An amount below 2^30 is stored exactly (q 0); a larger one keeps 9 or 10
  significant figures (`units >= 107,374,182` when q > 0). Only `stored` is escrowed: `amount - stored < 10^q` never
  leaves the maker. q is set per order (a pool order, each batch sub-order, a takeThenRest's rest) when its amount is
  stored (place, modify, a batch post, replace or modify, a rest) and fills never change it. q cannot be recomputed
  from a stored amount (107,374,182 units at q store what 1,073,741,820 units at q - 1 do): read it from the word or
  the event.

  | Amount | q | units | Stored | Dropped |
  | --- | ---: | ---: | --- | ---: |
  | 1.111e18 | 10 | 111,100,000 | exact | 0 |
  | 1,123,456,789,123,456,789 | 10 | 112,345,678 | 1.12345678e18 | 9,123,456,789 |
  | 1e19 | 10 | 1,000,000,000 | exact | 0 |
  | 4e14 | 6 | 400,000,000 | exact | 0 |
  | 5e8 | 0 | 500,000,000 | exact | 0 |
  | 2e9 | 1 | 200,000,000 | exact | 0 |
  | 2^30 - 1 | 0 | 1,073,741,823 | exact | 0 |
  | 2^30 | 1 | 107,374,182 | 1,073,741,820 | 4 |

- **minQuote.** Every resting order satisfies `stored x P(t) >= minQuote`, checked without a division: d >= 43,
  `stored x m x 10^(d - 43) >= minQuote`; else `stored x m >= minQuote x 10^(43 - d)`. `stored == 0` always fails;
  minQuote 0 accepts any stored >= 1. A failure is SizeOutOfRange.
- **Per-order rounding**, in the book's favour: an ask escrows `stored` base, a bid `quoteUp(stored, t)`; a cancel
  refunds an ask `open` base, a bid `quoteDown(open, t)`; fills pay an ask `quoteDown(filled, t)` quote, a bid `filled`
  base, with a fee `feeDown(filled, t, feePpm)` split at the settle (5.4). A bid of 1.23456789e18 at tick 26,234,567 (P
  2.34567e-9) escrows 2,895,888,863 (ceil of 2,895,888,862.54); its cancel refunds 2,895,888,862. A take rounds once
  on its exact sum (3, 5.6).

### 1.3 Token ids

Only `listMarketQuote` registers tokens (base, then quote): the n-th distinct token address is id n, and the listing
logs both addresses (`MarketListed`), so the n-th distinct token among MarketListed's (base, quote), in log order, is id
n. Ids run to 2^32 - 1 (`tokenCount()`; a new token past it is TokenRegistryFull). `deposit(token, amount)` refuses,
after the lock: UnknownToken (no listing registered it), ZeroSize (0), AmountOverflow (above 2^255 - 1, the most an
account holds, or a credit past it), all before the pull. `withdraw` and `withdrawTo`: BadAddress (`withdrawTo` to 0 or to the book, first),
UnknownToken, InsufficientBalance (above the balance, however large). None of them adds a token. A withdraw of 0 of a
registered token succeeds and logs `Withdraw(.., 0)`. A multicall DEPOSIT or WITHDRAW takes only a registered id (a
nonzero `tokenAddr(id)`, else BadOp). An indexer with every log since the book's deployment numbers tokens itself; one
that starts later reads `tokenId(token)`.

### 1.4 Pool positions and order ids

A pool order lives in **position** `pos` (uint32) of a version of its market. Positions are per version (the version's
C hashes into the slot): position 7 of two versions is two positions, which can hold two live orders at once. An order
rests in the version current when it was placed and stays there. Its identity is `(marketId, version, pos)`; its
on-chain **order id** is `pos | tag << 206` (the version's tag in bits 206-255, bits 32-205 zero, no market id: two
markets can have equal order ids), which `place` and a takeThenRest's rest return and which `cancel` and `claim` take
with their flags at bits 32-39. Position 7 of version 1 of market 1 above:
`0x0001000c80000000000000000000000000000000000000000000000000000007`; of its version 3:
`0x0003004b04e20000000000000000000000000000000000000000000000000007`. Positions are reused: after an order is cancelled
or fully claimed the position is free for anyone's next order in that version, so an order id names a position, not one
order for all time. Indexers that keep history number each position's orders (its **incarnation**, 1-based): the n-th
order to rest in a position is `(marketId, version, pos, n)`. A modify keeps the incarnation.

Storage slot of a position: `keccak256(C 32 | pos u32 | 0x01)` (37 bytes), C the version's.

### 1.5 Batch slots

A batch lives in a **slot** (uint16) of its maker and a version of its market: `(marketId, version, maker, slot)` (one
maker's slot 0 in two markets, or in two versions of one market, is two slots). A slot holds up to four **sub-orders**
(indices 0-3), each on its own side (a bid or an ask), every one on chain, in two storage words: the **main word** at
`key = keccak256(C 32 | maker 20 | slot u16 | 0x02)` (55 bytes, C the version's) and the **settlement word** at
`key + 1` (2). A sub-order is priced, sized and escrowed like a pool order of its own (its own tick, q and side); the
slot shares the words and one call.
A post rests in the current version; every other operation names the slot's version by its tag (3).

### 1.6 Accounts

A balance is `(owner, tokenId)`: one account per owner and token. Owner `address(0)`'s account of a token is the
protocol's **fee pot**. No call carries an account: a market's calls use the caller's accounts of its two tokens, a
deposit or withdrawal the caller's account of its token, and only msg.sender's accounts move in any call (nobody credits
or debits another owner's account). `balanceOf(tokenId, owner)` reads one (UnknownToken for an id of 2^32 or more, which
would read another owner's account; an id below it that no listing registered reads 0). An owner holds up to 2^255 - 1,
as the pot does (a deposit above it, or a credit past it, reverts AmountOverflow).

### 1.7 Maker shares and fee floors

A fill's fee is split when its maker settles (5.4): the maker's part at its version's share (bps, C's makerBps), the
pot the rest. A market's share is its own from its listing on, set at three levels by the owner:

- the **global** share (`setGlobalMakerShare(uint24 bps)`; the book deploys at **0**: the protocol takes the whole
  fee of every market listed until the owner sets one) and the global fee floor, the constructor's third argument (the
  book is born with it and logs it, GlobalFeeFloorSet, 0 included), which `setGlobalFeeFloor(uint32 feePpm)` moves;
- a **pair**'s share and floor (`setPairMakerShare(tokenA, tokenB, uint40 bps, bool pairSet)`, `setPairFeeFloor(tokenA,
  tokenB, uint32 feePpm, bool pairSet)`: set with `pairSet` true, 0 included; lifted with false and a value of 0),
  keyed by the two addresses sorted, either token as base, before the tokens are registered too;
- a **market**'s share (`setMarketMakerShare(uint256 marketId, uint48 bps)`): its next version (1.1). Orders placed
  from then on rest in it and settle at its share; orders resting in an earlier version keep theirs, so no share change
  reaches a fill already made or an order resting before it.

A listing takes its pair's share when the pair has one set (0 included: set is not "none"), else the global share, into
its C, and needs a fee at least its pair's floor when set (it may be below the global floor, 0 included), else the
global floor (FeeTooLow). The global and pair setters reach later listings only. `pairDefaultsOf(tokenA, tokenB)`
returns `(floorPpm, globalFloorPpm, floorSet, makerBps, globalBps, shareSet)`: the pair's floor and share as a listing
meets them (the pair's when set, else the global) and the global two (any pair gives them: `pairDefaultsOf(address(0),
address(1))`). Refusals, each after NotOwner and Locked: `setGlobalMakerShare` MakerShareTooHigh (above 10,000);
`setPairMakerShare` BadMarketConfig (tokenA == tokenB), MakerShareTooHigh (above 10,000, a lift's value too),
BadMarketConfig (a lift with bps != 0); `setMarketMakerShare` 1.1; `setGlobalFeeFloor` BadMarketConfig (above 1,000,000),
FeeStepTooLarge (more than 10,000 ppm from the global floor in force); `setPairFeeFloor` BadMarketConfig (above 1,000,000
or tokenA == tokenB), BadMarketConfig (a lift with feePpm != 0), FeeStepTooLarge (the floor a listing of the pair meets
moved more than 10,000 ppm: from the pair's own when set, else the global one, to the floor set, or the global one for
a lift). No token code check: any address names a pair.

**Fee steps.** Each owner call moves a fee or a floor by at most 10,000 ppm (1% of the quote), up or down:
`setMarketFee` the market's fee (from its current version's), `setGlobalFeeFloor` the global floor (and with it the
floor of every pair with none of its own), `setPairFeeFloor` the floor the pair's listings meet. So a pair's first
floor is within 10,000 ppm of the global one, and a pair whose floor is further from the global one is stepped toward
it before it is lifted. The step is per call: several calls, in one transaction too, go further. In setMarketFee it
comes after NoChange; in the floor setters it is the last check, so every earlier error keeps its place whatever the
step; the floor the book is born with takes none. The floor setters have no NoChange: the same value passes and logs
again.

## 2. Storage words (for verification and seeds)

Layout of the book's storage: owner 0, pendingOwner 1 (marketCount at its offset 20, bits 160-191; the global fee floor
at offset 24, bits 192-215), feeRecipient 2 (the global maker share at offset 20, bits 160-175; listingFee at offset
22), tokenCount 3, tokenId 4, tokenAddr 5, `_accounts` 6, `_pairDefaults` 7, `canListProprietaryMarkets` 8,
`proprietaryMarketPolicy` 9, `_markets` 10 (the market registry, the last: a fixed array of 2^32 words).

**Registry word** at slot `10 + marketId` (not hashed): the market's current C, written by its listing and rewritten by
each fee or share change; zero for an id never listed. `configOf(marketId)` reads it. Older versions' Cs are in no
storage word: an indexer knows them from MarketListed and MarketConfigSet.

**Position word** (`orderWord(C, pos)`, the slot of 1.4, C a version's): tick 0-25 | q 26-32 | open 33-62 | filled 63-92
(units of 10^q, unclaimed) | isBid 93 | USED 94 | 95 zero | owner 96-255.

- zero: never written. Whatever the word holds, a call that rests an order reads the registry (3): UnknownMarket for a
  word that is no listed market's K (place, rest, post), MarketFrozen for an older version (modify, replace).
- warmed: exactly `1 << 94`.
- **free**: open and filled zero (the only busy test the book makes): zero, warmed or dead.
- **dead**: bits 0-92 zero; isBid, USED and the owner kept (a dead bid is `1 << 94 | 1 << 93 | owner << 96`). A cancel,
  and a claim that leaves nothing open, write the word dead.
- **live**: open or filled nonzero.
- `orderOf(C, pos)` decodes a live word: (tick, open x 10^q, filled x 10^q, isBid, owner) in base wei; all zero
  otherwise. q is in the word only.

**Main word** (`batchOf(C, maker, slot)`'s `word`, C a version's): bit 0 zero | USED 1 | sub-order i (61 bits) at
`2 + 61 i` (2, 63, 124, 185) | side D_i at bit 246 + i (1 a bid; 0 while that sub-order is empty) | bits 250-255 zero.
A sub-order, from its own lowest bit: tick 0-25 | q 26-30 | open 31-60 (units). The side is the sub-order's own, the
same bit the post, replace or modify passed at params 136 + i. Params bit 3 (there is no slot-wide side) is BadBatch
and rests nothing. A take fills a sub-order only on the side it consumes (a buy consumes asks, side bit clear).

**Settlement word** (`batchOf`'s `set`, at key + 1): base_i (units) at `30 i` (0, 30, 60, 90) | bits 120-254 zero |
USED 255. base_i is sub-order i's open units as of its last maker settlement.

- A sub-order is **empty** iff its 61 bits are zero, **live** otherwise (`liveMask(word)`). A live sub-order's fills
  are `(base_i - open_i) x 10^q_i`, and `base_i >= open_i`. `filledMask(word, set)`: the live indices with base_i !=
  open_i.
- **An empty sub-order's base_i is left over and means nothing**: a cancel, or a claim that empties a sub-order, does
  not rewrite it, and nothing reads it until the index rests an order again, which rewrites it.
- A take writes the main word only (`open_i -= x`); the settlement word moves only in `manageBatchSubs`.
- Each sub-order rests on its own side D_i: written when it rests (a post, a replace or a modify, from params
  136 + i) and cleared when it empties (a settle, or a claim that leaves nothing open). A post or a replace sets USED,
  and USED is kept: a slot settled out reads `2`. A never-written slot reads 0 in both words (a take finds nothing
  open). A slot is free for a post when every sub-order is empty.
- How each kind writes the settlement word (3, manageBatchSubs): a post, and a replace of a slot with nothing live,
  rebuild it from USED (`USED | Σ units_i << 30 i` over the rested indices; every other base 0); every other kind
  starts from the stored word, sets base_i := units_i for each rested index and base_i := open_i for each claimed
  sub-order that stays live, leaves the bases of the sub-orders it empties, and stores the word only when it changed
  (a cancel never changes it).

**Listing word** at `keccak256(listing parameters bytes 4-31 | 0x04)` (29 bytes): the listing parameters are C at
version 1 without its share, version and id (`base | quote << 32 | spacing << 64 | minQuote << 74 | feePpm << 188`, the
fee the market was listed at), so one set of them has one listing word. It holds the market's id, written by the
listing and never again: zero until listed (MarketExists after). Market 1 above: the word at
`0x45e2ed5d553c4147d4da89b9d9416d3eaf3c1e6b12b30a86ca3e846104099f41` holds 1. `makerShareOf` reads the registry, not
this word (1.1).

**Account word**: the `_accounts` mapping at storage slot 6, key `tokenId | owner << 32`, so the slot is
`keccak256(abi.encode(key, 6))`; an owner's word is amount 0-127 | USED 255. The fee pot's key is `tokenId` (owner 0)
and its word amount 0-254 | USED 255; `balanceOf` returns every bit but 255.

**Pair word**: the `_pairDefaults` mapping at slot 7, keyed by the pair's addresses sorted (token0 < token1), at
`keccak256(abi.encode(token1, keccak256(abi.encode(token0, 7))))`: floorPpm 0-23 | FLOOR_SET 24 | makerBps 32-45 |
SHARE_SET 46; zero: neither set. Each setter rewrites its own field and SET bit and keeps the other's (a floor of 777
and a share of 4,321 both set: `0x50e101000309`). The words cannot be enumerated: an indexer knows them from the Pair*
events since the deployment, or reads `pairDefaultsOf` one pair at a time.

## 3. Calls and their packed words

Every market entry takes the market's key K first (`k`) and its scalars in one word `p`; an entry that acts in a
version carries that version's tag in `p`'s bits 206-255, and the book forms the version's C as `k | (p >> 206) << 174`.

| Call | p layout | Returns |
| --- | --- | --- |
| `place(K, p)` | isBid 0 \| tick 1-26 \| amount 27-138 \| pos 139-170 \| flags 171-178; no tag (k must be K exactly) | orderId = landed pos \| the current tag << 206, stored |
| `cancel(K, p)`, `claim(K, p)` | pos 0-31 \| flags 32-39 \| the order's version's tag 206-255: `p` is the order id \| flags << 32 | -, proceeds (claim) |
| `modify(K, p)` | pos 0-31 \| newTick 32-57 \| newAmount 58-169 \| flags 170-177 \| the tag 206-255 (the current version's) | stored |
| `take(K, list, p)` | buyBase 0 \| amount 1-112 \| mode 113-120 \| maxLeft 121-197 \| 198-205 not read \| the tag 206-255 (the version whose orders the list names) | baseAmount, quoteAmount |
| `takeAndPay(K, list, p, to)` | as `take`'s; `to` the wallet the taker's proceeds are paid to (0: the caller's account) | baseAmount, quoteAmount (as the take settled them) |
| `takeThenRest(K, list, p)` | buyBase 0 \| amount 1-112 (base wei) \| mode 113-120 \| limitTick 121-146 \| pos 147-178 \| 179-205 not read \| the fills' tag 206-255 | baseAmount, quoteAmount, rested, restOrderId |
| `manageBatchSubs(K, p, amountWords)` | kind 0-3 (0 post, 1 replace, 2 modify, 3 cancel, 4 claim; 5-15 BadBatch, so bit 3 is refused: there is no slot-wide side) \| slot 4-19 \| flags 20-27 \| mask 28-31 \| ticks of orders 0-3 (26 bits) at 32, 58, 84, 110 \| sides of orders 0-3 at 136-139 (s_i, 1 a bid; read by a post, a replace and a modify, for each order it rests) \| 140-205 not read \| the slot's version's tag 206-255 (a post reads none); `amountWords` (`uint256[2]`): [0] amount0 0-111 \| amount1 112-223, [1] amount2 0-111 \| amount3 112-223 | - |
| `multicall(settle, data)` | see 3.2 | - |
| `deposit(token, amount)`, `withdraw(token, amount)`, `withdrawTo(token, amount, to)` | plain ABI | - |

What the book reads for the version: an entry that rests a new order (place, takeThenRest's rest, a batch post, a
multicall run under a header K) reads the registry: `k` must be a listed market's K exactly (a word with any tag bit, an
older version's C included, is UnknownMarket) and the order rests in the current version. One that rests an order again
in place (modify, a batch replace or modify, a multicall PLACE or MODIFY under a header C) reads it to check the version
named is the current one (MarketFrozen for another tag of a listed key, UnknownMarket for a key no market has). One that
fills or settles (take, takeAndPay, takeThenRest's fills, cancel, claim, a batch cancel or claim) reads nothing: the C
finds its orders by their slots, and a tag no version has finds none. `k` is not checked there: a `k` with tag bits of
its own is or-ed with the params' tag, and the or of two tags can happen to be another real version's (a fee changed and
set back gives a version whose tag bits contain the first's), whose orders the call then reaches as their owner could
anyway. Send K.

`orderOf` returns (uint256 tick, uint256 open, uint256 filled, bool isBid, address owner) and `batchOf` (uint256 word,
uint256 set).

**Settle flags** (place, cancel, claim, modify, manageBatchSubs, multicall): WALLET 0x02: escrow pulled from the wallet,
proceeds and refunds pushed to it. AUTO 0x04: escrow from the account first and the shortfall from the wallet; proceeds
and refunds to the account. WALLET | AUTO (0x06): escrow as AUTO, proceeds and refunds pushed to the wallet. 0: accounts
only. CALLBACK 0x08: what the call would pull from the caller's wallet (WALLET's or AUTO's pulls, and a multicall's
DEPOSIT ops, which pull whatever the flags) the caller pays instead when the book calls
`IOloPayCallback.oloPayCallback(token, amount)` on it, once per token pulled, under the lock; the book's balance of the
token must grow by exactly that amount (FeeOnTransfer otherwise, more refused too), and a caller with no code is
BadAddress. Without WALLET or AUTO it changes nothing but a multicall's DEPOSITs. `place` flags bits 4-7 are probes
(when `pos` is busy, try pos + 1 .. pos + k mod 2^32 and land on the first free one, k <= 15); bit 0 must be zero.
`cancel`, `claim`, `modify` and `manageBatchSubs` take 0x0e only (CALLBACK changes nothing where nothing is pulled). Any
other bit reverts BadFlags. Batch slots do not probe.

**Locks**: place, modify and manageBatchSubs lock the book when their flags & 0x0e; cancel and claim when flags & 0x02;
take and takeThenRest when mode & 0x0d; takeAndPay, multicall, deposit, withdraw, withdrawTo and collectFees always;
otherwise a call requires the book unlocked. Either way a call inside a held lock reverts Locked, the first of its
refusals (the owner's setters check the owner first).

**Take mode** (bits 113-120): WALLET 0x01 (settle through the wallet, else the caller's accounts), QUOTE 0x02 (`take`
and `takeAndPay` only: the amount is quote wei), AUTO 0x04 (what the taker pays comes from its account as far as it
reaches and the rest from the wallet; what it receives goes to the account, to the wallet with WALLET too), CALLBACK
0x08 (what the wallet pays the caller pays by `oloPayCallback`, as the settle flag), FOK 0x80 (`take` and `takeAndPay`
only); `takeThenRest` takes WALLET, AUTO, CALLBACK (its fills and its rest's escrow paid together) and its rest's probes
0x70 (at most 7). Any other bit is BadFlags (the probes in a `take`, QUOTE and FOK in a `takeThenRest`). An amount of 0
is ZeroSize.

**takeAndPay** is `take` with the taker's proceeds (the base a buy receives, the quote a sell receives) transferred to
`to`, or credited to the caller's account when `to` is 0, whatever WALLET says; WALLET, AUTO and CALLBACK say only where
the payment comes from. The caller is the taker: a proprietary market admits the caller, the Take event names it, and
only its own account and wallet pay. WALLET | CALLBACK (mode 0x09) is a router's swap: the input by the caller's
callback, the output straight to `to`. A token that charges on transfer delivers `to` less than the amounts returned.
No book log names `to`: proceeds paid to a wallet other than the caller's are the output token's `Transfer(book, to)`,
so an indexer that counts what a take moved for each wallet reads that log, or counts them the caller's and is wrong
for such a take (the reference indexer, script/olo/OloIndexer.sol, reads only the book's and the router's logs and
does the latter).
A take has no bound on its whole price: every listed order is bounded only by its entry's tick (3.1). A take fills one
version, the one its tag names: a tag no version has (or none) fills nothing.

- **Base mode** (the amount is base wei): each order the walk reaches fills `x = min(open, floor(remaining / 10^q))`
  units of its own q; `remaining -= x x 10^q`; a zero x is skipped and the walk goes on; it stops when remaining is 0
  (later entries and segments are not read). So E(A), the base filled, is at most A.
- **Quote mode** (the amount A is quote wei): no base cap; each order fills the most whole units the budget still
  affords, and the walk reads **every** entry. A buy pays (quote and fee) at most A, a sell receives (quote less fee) at
  most A. The budget is a bound Q <= Q* = N / Y on the exact quote, f = feePpm / 10^6: a sell `N = A x 10^6, Y = 10^6 -
  feePpm`; a buy with feePpm 0 `A / 1`; else `n1 = floor(A x 10^6 / (10^6 + feePpm))`, `n2 = (A - n1 - 1) x 10^6`, Q* =
  `n1 / 1` if `n1 x feePpm >= n2`, else `n2 / feePpm`. In the walk's terms (the exact sum below) it caps the sum at
  decade e: e >= 43 `floor(N / Y) / 10^(e - 43)`; else `floor(N / Y) x 10^(43 - e) + (N mod Y) x 10^(43 - e) / Y`. Per
  order (perUnit = 10^q x m): when the sum is nonzero and d >= low, `room = (cap - sum) / perUnit / 10^(d - low)`; else
  (the first fill, or a lower decade) `scaled = sum x 10^(low - d)` (AmountOverflow if `sum >= 2^235 / 10^(low - d)`),
  `room = (cap(d) - scaled) / perUnit`, and cap := cap(d) when room and open are nonzero; `x = min(room, open)`. Where
  the walk stops short at an order with units left, c the exact quote of one of its units, what is left of A is below `c
  x (1 + f) + 1` (buy) or `c x (1 - f) + 2` (sell).
- **The exact sum, one rounding.** The walk keeps `sum` aligned to the lowest decade `low` it met (the quote is Q = sum
  x 10^(low - 43)): a fill of `a` base wei in the sum's decade adds `a x m`; in a higher one `a x m x 10^(d - low)`; in
  a lower one `sum = sum x 10^(low - d) + a x m; low = d`; AmountOverflow when the sum would reach 2^235. At the end,
  low >= 43: `quote = sum x 10^(low - 43)`, `fee = ceil(quote x feePpm / 10^6)`; else with `div = 10^(43 - low)`: `quote
  = buy ? ceil(sum / div) : floor(sum / div)`, `fee = ceil(sum x feePpm / (10^6 x div))`. baseAmount is the base filled.
  A buy pays `quoteAmount = quote + fee`; a sell receives `quoteAmount = quote - fee` (SellBelowFee if fee >= quote: a
  sell that would receive nothing is refused, so a logged sell has quote > fee and receives at least a wei). The same
  numbers as one rational (the core's `test/TakeRef.sol`): `Q_num = Σ x_i x 10^q_i x m_i x 10^d_i` over 10^43, quote
  = ceil (buy) or floor (sell) of `Q_num / 10^43`, fee = `ceil(Q_num x feePpm / 10^49)`.
- **FOK** (0x80, `take` only): nothing filled reverts FokNotFilled iff amount > maxLeft; otherwise `left` = the base not
  filled (base mode) or `amount - quoteAmount` (quote mode), and the take reverts FokNotFilled iff left > maxLeft.
  maxLeft (77 bits, params 121-197) is in the amount's unit; 0 is strict; without 0x80 it is not read.
- **Settlement** moves only what filled: account mode debits what the taker pays from its account and credits what it
  receives; wallet mode pulls the one and pushes the other. **The unfilled part never leaves the caller**: base mode's
  `A - E` is never pulled or debited, a quote-mode buy's `A - paid` neither, a quote-mode sell simply receives less. The
  fee stays in the book until the makers settle (5.5).

**takeThenRest**: a base-mode walk of the version the params' tag names, then the remainder r rests in the market's
**current** version at limitTick iff `toUnits(r)`'s stored amount is worth at least minQuote there; a smaller remainder,
and `r - stored` of a rest, stay with the taker (nothing is pulled for them). Whenever r > 0 the limit must be a maker
tick, else TickOutOfRange (the whole call, fills included), even when r would not rest. When it rests, `k` must be the
market's K exactly (UnknownMarket otherwise); the fills alone take any word (an older version's C as `k` with no tag
in the params fills that version, and passes when nothing rests). The rest lands in `pos` or one of its probes (all
busy: SlotBusy, the whole call). Its escrow (a buy's rest is a bid escrowing quote, a sell's an ask escrowing base: the
token the take pays either way) settles with the fills, one pull from the wallet or one debit of the account. The
returns are the fills' alone, `rested` (the stored rest) and `restOrderId` (the rest's order id, its position and the
current version's tag, 1.4; 0 exactly when nothing rested). Nothing filled: no Take, and the escrow alone moves.

**Refusals, in order** (each list starts after Locked; the setters' are NotOwner, then Locked):

- place: TickOutOfRange (not a maker tick of k's spacing); SizeOutOfRange (k's minQuote); UnknownMarket (k not a listed
  market's K exactly: a current C, an older C, K with a tag bit, another id, zero); BadFlags (bit 0); SlotBusy (the
  position and every probe live); the escrow (InsufficientBalance, token errors). No MarketFrozen.
- cancel: BadFlags; NoOrder (no live order in the version the tag names: no tag, an unknown tag, an unknown key);
  NotOrderOwner. claim: the same, then NothingToClaim (no fills). No registry read: an older version's order cancels
  and claims.
- modify: BadFlags; MarketFrozen (a listed key with a tag not the current version's: an older one or none, even on an
  empty position) or UnknownMarket (a key no market has); NoOrder; NotOrderOwner; TickOutOfRange; SizeOutOfRange;
  NoChange (`newTick == tick && stored == open x 10^q`, base wei, and no fills to pay); the flows (InsufficientBalance,
  token errors). A modify to the order's own tick and open amount with fills **keeps the order**: it pays the fills as
  a claim does (Claimed, then Modified with the same tick and amount) and moves no escrow (5.4).
- take: BadFlags; ZeroSize; the walk (BadTakeList, AmountOverflow); nothing filled: FokNotFilled (FOK and amount >
  maxLeft) or (0, 0) with **no event** (a tag no version has fills nothing); SellBelowFee (a sell with fee >= quote);
  FokNotFilled; the settlement (InsufficientBalance, AmountOverflow on a credit past 2^255 - 1, TransferFailed,
  FeeOnTransfer; with CALLBACK, BadAddress for a caller with no code and whatever its callback reverts with); then Take.
- takeAndPay: BadAddress (`to` the book itself); NotAdmitted (a proprietary market's policy refuses the caller); then
  `take`'s list, its payout to `to` after the payment is taken; then Take.
- takeThenRest: BadFlags (QUOTE, FOK, any bit but WALLET, AUTO, CALLBACK and the probes); ZeroSize; the walk;
  TickOutOfRange (r > 0 and the limit not a maker tick, whether or not r rests); UnknownMarket (only when the rest
  rests, worth minQuote, and k is not a listed market's K exactly); SlotBusy (the rest's place); SellBelowFee; the
  settlement of fills and escrow; then Take (if anything filled), Placed (if rested). An older version's C that fills
  everything passes.
- manageBatchSubs: (calldata under 132 bytes reverts in the ABI decoder, with empty revert data, before Locked) by
  kind (below); the rested orders, all checked, by priority NoChange > TickOutOfRange > SizeOutOfRange; BatchUpdated;
  then the flows.
- listMarketQuote, setMarketFee, setMarketMakerShare: 1.1. warmPool(marketId, from, n): BadWarmRange (n 0 or above
  512); UnknownMarket (an id never listed); it warms the current version. collectFees(token): UnknownToken (a token no
  listing registered), then the transfer. The owner's setters: NotOwner first, then Locked; the share and floor
  setters' own refusals (1.7); setFeeRecipient BadAddress (0 or the book). transferOwnership: NotOwner;
  acceptOwnership: NotPendingOwner. The constructor `(feeRecipient, ext, globalFeeFloor)`: BadAddress when ext has no
  code (0, a wallet, or the book's own address), then BadAddress when feeRecipient is 0 or the book's own address, then
  BadMarketConfig when globalFeeFloor is above 1,000,000 (a uint256, checked before it is narrowed).

**manageBatchSubs** acts on one slot of one version a call and logs exactly one BatchUpdated (4.2). Its four orders'
amounts are its `amountWords`, a static `uint256[2]` (two ABI words, no offset), two a word: [0] = amount0 0-111 |
amount1 112-223, [1] = amount2 0-111 | amount3 112-223 (bits 224-255 of each not read). The calldata is always 132
bytes, `selector | K | p | aw0 | aw1`, so a typed ABI encoder sends every order; shorter calldata reverts in the ABI
decoder (empty revert data), and bytes appended after the arguments are not read. A cancel and a claim read neither
word (`[0, 0]`). An order is **named** iff its tick or its amount is nonzero; an order of 0 is none. Fields a kind
does not read are ignored (sides: post, replace and modify; mask: modify and cancel; orders: post, replace and modify).
A post rests in the market's current version (`k` must be its K); every other kind acts in the version the tag names.
With W and B the slot's main and settlement words before, `live = liveMask(W)` and `filled = filledMask(W, B)`, each
kind settles (S), claims (K) and rests (R) these indices, S and K each on its sub-order's side in W (D_i), R each on
its order's side s_i:

| Kind | Refusals, in order | S | K | R | New side | acted (BatchUpdated) |
| --- | --- | --- | --- | --- | --- | --- |
| 0 post | UnknownMarket (k not a listed market's K exactly, the registry first); BadFlags; SlotBusy (live != 0); ZeroSize (nothing named) | - | - | the named orders | s_i | R |
| 1 replace | BadBatch (kind 5-15); BadFlags; MarketFrozen or UnknownMarket (the tag not the current version's); ZeroSize | live | - | the named orders | s_i | R (not S) |
| 2 modify | BadBatch; BadFlags; BadBatch (mask 0); NoOrder (live 0); MarketFrozen or UnknownMarket | mask & live | - | mask | s_i (a live sub-order keeps its side only when s_i is its side) | mask |
| 3 cancel | BadBatch; BadFlags; BadBatch (mask 0); NoOrder (live 0, or mask & live 0) | mask & live | - | - | - | mask & live |
| 4 claim | BadBatch; BadFlags; NothingToClaim (filled 0) | - | filled | - | - | filled |

The walk starts from the main word `USED` (post, replace: no sub-order and no side) or W (the others) and the
settlement word as 2 says, and takes S ∪ K ∪ R lowest index first, with sub-order i of W (tick t, q, open, side D_i),
base_i of B and `fills = (base_i - open) x 10^q`:

- S or K: the fills paid on D_i (an ask's `quoteDown(fills, t)` quote, a bid's `fills` base) with a fee `feeDown(fills,
  t, feePpm)` each, at the slot's version's fee; base_i := open; open 0: the sub-order emptied, D_i cleared (a claim
  stops here).
- S: the open amount refunded on D_i (an ask's `open x 10^q` base, a bid's `quoteDown(open x 10^q, t)` quote); the
  sub-order emptied, D_i cleared (its base left).
- R: order i rested as a maker's order (a maker tick; `toUnits` of its amount, at least one unit, worth minQuote; a
  modify's NoChange when its tick, stored amount and s_i equal the sub-order's tick, open amount and D_i and the
  sub-order has no fills to pay, `base_i == open_i`; a modify naming an empty index with order 0 is NoChange too) and
  escrowed on s_i (an ask's `stored` base, a bid's `quoteUp(stored, t)` quote); sub-order i := `t | q << 26 | units <<
  31`, D_i := s_i, base_i := units. A live sub-order named on the other side is a changed order even at the same tick
  and amount: S settles it on its old side and R escrows it on the new one.
  With fills (`base_i != open_i`), an order of the same tick, stored amount and side is **kept**: S pays its fills, and
  its refund and escrow cancel, a kept bid getting back `quoteUp(stored, t) - quoteDown(stored, t)` (0 or 1 wei) in
  quoteIn, so no escrow moves for it.
  A fully filled sub-order (open 0, its tick in the word) named at its tick with amount 0 is kept and stores 0:
  SizeOutOfRange.

So a replace settles every live sub-order, named or not, and rests the new ones on the sides their own bits name.
A replace of a slot with nothing live is a post (no SlotBusy). The indexer's three replace paths are not one bucket.
A slot with nothing live is the empty path. A replace that rests a sub-order which was already live on the other side
is the flip path. A replace that keeps every sub-order which still rests on the side it had is the kept path. An index
that was settled, so its side bit clears, is not a flip: a test of `(newWord ^ oldWord) & sideMask != 0` would count
three bids replaced by two bids as a flip, because index 2's bit goes from 1 to 0. It is the kept path. Replacing
those two live bids with asks is the flip path. A modify rests each named index on its s_i: a live sub-order keeps its
side only when s_i is its side, so a caller passes each named live sub-order's side (D_i of `batchOf`'s word) to keep
it, and an s_i left 0 turns a bid into an ask at the order's tick. A modify leaves unnamed sub-orders untouched, turns a
named empty index into a new sub-order, and cannot empty one (an amount of 0 is SizeOutOfRange: cancel it). A claim
takes no mask, keeps open units resting and empties a sub-order with nothing open.
The flows: `part = floor(F x makerBps / 10,000)` once on the call's summed fee F at the slot's version's share, the pot
`F - part`;
the maker's quote flow `quoteIn + part - quoteOut` and base flow `baseIn - baseOut`, signed, one account (or wallet)
movement per token.

**Mixed sides, worked.** Slot 7, flags 0, an ask (order 0) at tick 34,200,100 of 1,000,000 base wei and a bid (order 1)
at tick 34,190,000 of 2,000,000 (tick 34,200,000 is a price of 1.0 on 6-decimal tokens). `p` is shown without the tag:
every kind but a post sends `p | tag << 206`, the tag of the slot's version. `test/OloBatchSides.t.sol` holds each
word to the core's encoder and to the book.

| Call | `p` (before the tag) | `amountWords[0]` | Sides after (D_0, D_1) |
| --- | --- | --- | --- |
| post both | `0x020000000000000826cac209da2400000070` | `0x1e848000000000000000000000000f4240` | ask, bid |
| modify order 1 to 3,000,000, s_1 = 1 | `0x020000000000000826cac000000020000072` | `0x2dc6c00000000000000000000000000000` | ask, bid |
| the same modify with s_1 = 0 | `0x000000000000000826cac000000020000072` | `0x2dc6c00000000000000000000000000000` | ask, ask |
| a post of the bid alone (as order 0) with bit 3 set for a slot-wide side | `0x0209b2b000000078` | `0x1e8480` | BadBatch, nothing rests |

`amountWords[1]` is 0 throughout. The third call is the one an encoder that leaves s_i 0 to "keep the side"
sends: it settles the bid on its side (its quote refunded) and rests an ask of 3,000,000 at 34,190,000, below the
price, escrowing the maker's base. An encoder writes s_i for every order it rests, a modify's included, from the side
it means (`batchOf` for the side a sub-order has).

### 3.1 Take list

A sequence of segments `kind u8 | len u16 | bytes[len]` (len in bytes), walked in order. Every position and slot a list
names is in the version the take's tag names: a list names one version's orders, and another version's take a take
(a router hop) of their own.

- kind 0, pool entries, 8 bytes each: `pos u32 | tick u32` (at most 8,191 a segment; a longer pool list takes several
  segments). The order in `pos` fills if it has open units, is on the side the take consumes (`isBid != buyBase`: asks
  for a buy) and its tick is the entry's tick or better for the taker (<= for a buy, >= for a sell); it fills at its own
  tick. Otherwise it is skipped (dead, repriced worse, re-placed by someone else worse). An entry's tick is the taker's
  bound there, the most a buy pays (the least a sell receives): the tick seen, or the taker's limit (6). It is any u32
  and needs no spacing: an unbounded buy entry is 0xffffffff, an unbounded sell entry 0.
- kind 1, batch groups, each `maker 20 | slot u16 | mask u8 | an entry tick u32 per bit of mask, in index order` (`23 +
  4 x popcount(mask)` bytes, 39 naming a full slot). The main word is read once. Each sub-order the mask names is
  skipped when its own side is the taker's (a buy consumes asks, side bit 246 + i clear; a bid's bit is set), and a
  never-written word reads 0. The others, in index order while base is wanted, fill like a pool order (its own tick
  and q) unless it has nothing open or is worse than its entry. A sub-order the maker moved worse, replaced or
  emptied since the list was built is skipped alone; one moved better fills at its new tick. A group can name a slot an
  earlier group named: it reads the word as the earlier fills left it.

BadTakeList: an unknown kind, a segment whose len runs past the list, a kind 0 segment whose length is not a multiple of
8, a batch group with mask 0, mask above 15 or running past its segment. A segment's header is checked when the walk
reaches it, a group when the walk reaches the group. Base mode reads nothing after the fill that leaves no base
remaining (later entries, groups and segments, so a malformed one there does not revert); quote mode reads every entry.
An order fills at most once per take unless the list names it again (a later entry naming it sees the earlier fill).

### 3.2 Multicall stream

`multicall(settle, data)`: settle takes 0x0e only (BadFlags). `data = nM u8 | nM x word u256 | ops`; the header holds
market words only, each a market's **K** (bits 174-223 zero) or a version's **C**. An op names its word by index `c`
into the header and uses the caller's accounts of its market's two tokens. One stream moves at most 4 distinct token
ids across all its ops (a nonzero flow each; deposits and withdrawals included); a fifth reverts TooManyTokens. Ops, op
code first:

| Op | Code | Bytes | Layout after the code |
| --- | --- | ---: | --- |
| PLACE | 0x01 | 25 | c u8 \| tick u32 \| side u8 \| amount u112 \| pos u32 |
| CANCEL | 0x02 | 6 | c u8 \| pos u32 |
| CLAIM | 0x03 | 6 | c u8 \| pos u32 |
| MODIFY | 0x04 | 24 | c u8 \| pos u32 \| newTick u32 \| newAmount u112 |
| DEPOSIT | 0x05 | 21 | tokenId u32 \| amount u128 |
| WITHDRAW | 0x06 | 21 | tokenId u32 \| amount u128 |
| TAKE | 0x07 | 29 + len | c u8 \| flags u8 \| amount u112 \| maxLeft u80 \| len u16 \| list (`take`'s, 3.1) |

**TAKE ops** (v1-core 8ae05c4) lead the stream: the book runs them first, and a TAKE after any other op is
BadOp. A TAKE is `take` over its list in the version its header word names (K: the current one): flags bit 0 buyBase,
0x02 quote mode, 0x80 fill-or-kill with maxLeft its tolerance; with REST (0x04; no quote mode, no fill-or-kill) it is
`takeThenRest`, its probes at flag bits 4-6 and maxLeft's bytes holding the limit tick (u32), the rest's position (u32)
and a last u16 that is not read (the op's bytes 25-26: whatever they hold the op does the same, and the Ops event logs
them as sent, so a decoder takes them as they are), the rest in the market's current version. Any other flag bit is
BadFlags. The op's flags are not a take's mode byte: the stream's `settle` settles it with the other ops, its flows
joining the ledger, so what a later CLAIM or CANCEL releases pays for the take. Each TAKE logs its Take (only if it
filled) and a REST its Placed (only if it rested) as it runs, before the Ops event; a stream of TAKE ops alone logs no
Ops. An indexer applies those events as they come and skips each TAKE op in the Ops stream (29 bytes and its list's
length, bytes 27-28).

The book reads a header word only when an op names its index (a run: consecutive ops of one index). A **K** names the
market's current version, read from the registry when the stream switches to it: UnknownMarket for a K no listed
market has, a CANCEL-only run too; under K a CANCEL or CLAIM of an older version's order is NoOrder. A **C** names that
version: its CANCELs and CLAIMs settle its orders, current or older; the first PLACE or MODIFY of a run under it checks
it is the current version (MarketFrozen for another version of a listed key, UnknownMarket for a key no market has),
which reverts the whole stream. A word naming no market that no op switches to is no refusal. The Ops event logs the
header as sent: an indexer resolves a K to the market's version current at that log, and a C to its own version.

BadOp: op code 0 or 8 and up, a TAKE after another op, an op cut short by the stream's end, a header that runs past the data, a market index at
or past nM, a DEPOSIT or WITHDRAW token id no listing registered (`tokenAddr(id) == 0`). `side` bit 0 is the side (1 a
bid), bits 4-7 the probes, bits 1-3 zero (BadFlags otherwise). Refusals in order: Locked, BadFlags, BadOp (the header);
per op BadOp, then at a switch BadOp (the index) and UnknownMarket (a K no market has); PLACE: TickOutOfRange;
SizeOutOfRange; MarketFrozen or UnknownMarket (a header C, the run's first PLACE or MODIFY); BadFlags; SlotBusy. MODIFY:
MarketFrozen or UnknownMarket (a header C); NoOrder; NotOrderOwner; TickOutOfRange; SizeOutOfRange; NoChange, only
without fills. CANCEL and CLAIM: NoOrder; NotOrderOwner; NothingToClaim (CLAIM). A MODIFY to the order's own tick and
open amount with fills keeps it, as `modify` does. A PLACE that lands elsewhere than it named (it probed past busy
positions) is logged with its pos rewritten to where it landed (4.2, Ops). **PLACE and MODIFY amounts are logged as
given**: an indexer applies `toUnits` itself. DEPOSIT and WITHDRAW move `amount` between the wallet and the caller's
account whatever `settle` says (a DEPOSIT's pull netted per token with the stream's other wallet flows, and paid by the
caller's callback with CALLBACK) and log no Deposit or Withdraw. A stream of the header alone is valid.

**Moving orders to the current version**: one stream with the header [older C, K]: CANCELs (and CLAIMs) under index 0,
PLACEs under index 1, settled once. Batch slots move with two calls: a cancel naming the older version's tag, then a
post (under K).

## 4. Events

All events below are emitted by the OloBook address (the extension runs by delegatecall, so its events carry the book's
address too). Take only logs whose emitter is the book: OloBookExt (`ext()`) is a contract of its own whose
permissionless `listMarketQuote`, `warmPool` and `collectFees`, called on it directly, act on its own storage (which the
book never reads) and log MarketListed, PoolWarmed and FeesCollected from its own address, with a C and market id a
listing on the book could have (a real market's very C when the extension's own registry numbers the tokens and the
markets alike; its own owner is zero, so its admin entries revert and its own listing fee stays 0),
`FeesCollected(token, address(0), 0)` for a token its own listings registered and
`FeesCollected(address(0), address(0), its balance)` for the native currency. A sentinel that owns the book logs from
its own address (4.6). Topic 0 is the keccak256 of the signature.

The constructor logs `FeeRecipientSet`, then `GlobalFeeFloorSet` with the floor the book is born with (0 included), its
first two logs. The owner (the deployer), the global maker share (0), no pair defaults and the listing fee (0) start
without an event; read them with `owner()`, `pairDefaultsOf(any pair)`, `listingFeeCurrent()` and `feeRecipient()` when
an indexer first sees the book. A read in the deployment's own block sees the end of that block: an indexer that starts
at the deployment takes the constructor's values (share 0, listing fee 0) and the floor from its GlobalFeeFloorSet, and
every later event sets them in log order.

### 4.1 The maker packed word

`Placed`, `Modified`, `Cancelled` and `Claimed` carry `packed`:

| Bits | Field |
| --- | --- |
| 0-25 | tick (Modified: the new tick) |
| 26 | isBid |
| 27-31 | q, the order's (Modified: the new order's) |
| 32-143 | amount, base wei: Placed and Modified the stored amount; Cancelled the open amount refunded; Claimed the filled amount paid |
| 144-175 | pos |
| 176-223 | the market key: the version 176-191, the marketId 192-223 |
| 224-249 | Modified only: the old tick |
| 250-255 | (zero; Placed, Cancelled and Claimed: 224-255 zero) |

Example: an ask of 1e19 at tick 26,250,000 (q 10), position 7, market 2 at version 1:
`0x00000000000000020001000000070000000000008ac7230489e8000051908b10`. The amount is `units x 10^q`: units = amount /
10^q. The version's fee and share are the C its MarketListed or MarketConfigSet logged.

### 4.2 Catalogue

| Event | topic0 | Data |
| --- | --- | --- |
| `Placed(address indexed maker, uint256 packed)` | 0x7f83844ee16ab57c95950569409b49b833951c60a7115c84e39987ff2e753728 | packed (4.1) |
| `Modified(address indexed maker, uint256 packed)` | 0x432339483776f6e7267e74f376bd6eaf0155e0b9c400b17b8e1d6fbeac911f11 | packed (4.1) |
| `Cancelled(address indexed maker, uint256 packed)` | 0x36ea5cd5608625e789af0282eecdb4eae1cb7c1cf6d0ec3f9a84f35be850260b | packed (4.1) |
| `Claimed(address indexed maker, uint256 packed, uint256 amount)` | 0x987d620f307ff6b94d58743cb7a7509f24071586a77759b77c2d4e29f75a2f9a | packed (4.1), amount: the proceeds without the fee part (an ask's `quoteDown(filled, t)` quote, a bid's `filled` base) |
| `Ops(address indexed maker, bytes ops)` | 0x86f39e3ee163e612125dabc54fde9c7173712b1f2d6729c0aee67d15908ce802 | the stream as it ran (3.2): the header words as sent (K or C), each probing PLACE's pos rewritten to where it landed |
| `Take(uint48 indexed marketKey, address indexed taker, uint256 packed, uint256 baseAmount, uint256 quote, uint256 fee, bytes fills)` | 0x4c07ba3db217ac137e823b21232f1dc5d592a06e096514b0682c75aca3b1366f | marketKey: the version taken; packed = buyBase 0 \| count << 8 (the records); baseAmount the base filled; quote the exact sum rounded once (up a buy, down a sell), before the fee; fee the exact sum's fee at that version's feePpm, rounded up; fills (4.4). taker is the caller: a router's takes name the router |
| `BatchUpdated(address indexed maker, uint256 packed, uint256 word, uint256 set)` | 0x99fceb7e0de7f843a7ff80d07364bf82da8b377aa39c929313d0af88a3292cc3 | packed = kind 0-2 \| acted 8-11 \| slot 128-143 \| the slot's market key 144-191 (version 144-159, marketId 160-191), every other bit 0; word and set: the slot's two words after the call (`batchOf`) |
| `MarketListed(uint32 indexed marketId, address base, address quote, uint256 config)` | 0x22791d779fdf6dde978ee722bbd48f442cd63d0216ef35e14d7364a77e56dc07 | base, quote, C at version 1 (its share the one the listing resolved, 1.7) |
| `MarketConfigSet(uint32 indexed marketId, uint16 version, uint256 config)` | 0x8858f728c58765da9f71295b82cd76a93856fd0420308a3959652b00cf645855 | the market's next version and its C: `setMarketFee` or `setMarketMakerShare` (1.1) |
| `GlobalFeeFloorSet(uint24 feePpm)` | 0xe558cf0bb8489c74f598d3dee3551ea3ee2eb4924fac23ffa7c3b2579843f74f | ppm: logged by the constructor (the floor the book is born with, 0 included) and by `setGlobalFeeFloor` |
| `PairFeeFloorSet(address indexed token0, address indexed token1, uint24 feePpm)` | 0x91c01e0cbf9328f9e4d09df2fc850c0b9cce21cad73fb023877bb87ba52f8f74 | ppm; token0 < token1 |
| `PairFeeFloorLifted(address indexed token0, address indexed token1)` | 0x92c0dc1c1b1a44c2b224ad8e4b578e1ce0c01a4f8e5099ead4cf2f996cc1cc6c | none; token0 < token1 |
| `GlobalMakerShareSet(uint16 makerShareBps)` | 0x27953b5b6bb1527b4510bd6485c67db51e23e92ebb28205810df2fc2d5611446 | bps |
| `PairMakerShareSet(address indexed token0, address indexed token1, uint16 makerShareBps)` | 0x9063a8df0506185f9e40342ac75e4ef96c9197459a33ab13b101a1e049570ebb | bps; token0 < token1 |
| `PairMakerShareLifted(address indexed token0, address indexed token1)` | 0x6209291487cf2f5ff740df77a2a26eb5a2cbca59d1a143ef671419f6781081fb | none; token0 < token1 |
| `PoolWarmed(uint48 indexed marketKey, uint32 from, uint256 n)` | 0x6b64c95717b24600b26cd28cd4ad47e1655e28fc43279e001a77a8fc00b83ecb | positions from .. from + n - 1 (mod 2^32) of the version marketKey names; n is 1 .. 512 from `warmPool` (the current version), up to 65,535 from `listMarketQuote` (version 1) and any uint64 from `setMarketFee` (the version it made; from 0) |
| `Deposit(address indexed user, address indexed token, uint256 amount)` | 0x5548c837ab068cf56a2c2479df0882a4922fd203edb7517321831d95078c5f62 | amount |
| `Withdraw(address indexed user, address indexed token, address to, uint256 amount)` | 0x3115d1449a7b732c986cba18244e897a450f61e1bb8d589cd2e69e6c8924f9f7 | to (the wallet paid: the user for `withdraw`), amount |
| `FeesCollected(address indexed token, address to, uint256 amount)` | 0x9bcb6d1f38f6800906185471a11ede9a8e16200853225aa62558db6076490f2d | the whole pot; token 0: the book's whole native balance (the listing fees, and any ETH forced in; the book is never deployed where the native currency is also a token, DEPLOY_OLO.md, so that balance holds no deposits), logged also at 0 |
| `FeeRecipientSet(address feeRecipient)` | 0xbf9a9534339a9d6b81696e05dcfb614b7dc518a31d48be3cfb757988381fb323 | admin |
| `ListingFeeSet(uint80 fee)` | 0xbda594370e092f4d9d38d9e1be37f5f224bc27cd6fc0958b42368df7e2904ea5 | the native currency (wei) a listing pays from then on |
| `OwnerProposed(address indexed pending)` | 0x35b5da26a401fdbef2e1cfabeec2c10a6121d56f136be501a393c284cdd1af58 | `transferOwnership(a)` (a = 0 withdraws a proposal) |
| `OwnerSet(address indexed owner)` | 0x50146d0e3c60aa1d17a70635b05494f864e86144a2201275021014fbf08bafe2 | `acceptOwnership` |
| `ProprietaryMarketListed(uint32 indexed marketId, address indexed lister, address policy)` | 0x1cf7ebd0df34dfa912122b4e4d6b655e43fb3f89420eb75eb6f99c41d2caf2b2 | a proprietary market listed by `listMarketQuoteProprietary`, logged after its MarketListed (whose C has bit 170 set): the lister, and the market's policy, for good |
| `ProprietaryListerSet(address indexed lister, bool allowed)` | 0x6842c9b6b037156aaca0fde99c99252c2900ad3c7424c93d28c7d7ae1aa83df2 | the owner allows a lister to list proprietary markets, or stops allowing it (the markets it listed trade on either way) |
| `Flash(address indexed borrower, address indexed token, uint256 amount)` | 0x906595173063a4a05d98c6119db3f6cab149f39633cd334c4fd39ed6705bb93b | a flash: `amount` credited to the borrower's account, its callback run, the amount debited back; logged after the callback's own events (the account's net change is the callback's work alone) |

BatchUpdated's acted by kind: post and replace the orders rested (a replace's settled sub-orders are not in it: the
words show what is left), modify the named mask, cancel `mask & live`, claim the paid mask.

A buy pays `quote + fee` for `baseAmount`; a sell receives `quote - fee`. Filterable topics: by marketId, `MarketListed`
and `MarketConfigSet` (topic 1); by market key, `Take` and `PoolWarmed` (topic 1 = `marketId << 16 | version`: a filter
for one market lists its versions' keys and adds each new one at its MarketConfigSet, or filters client-side on
`key >> 16`). The pair events name the pair sorted, whichever order the owner passed. `Placed`, `Modified`, `Cancelled`,
`Claimed`, `Ops` and `BatchUpdated` index only the maker; their market key is in the data (packed bits 176-223 for the
maker events, 144-191 for BatchUpdated; `Ops`: the header's words, K or C, each with the marketId in its top 4 bytes).
No event records a pair's or the global setting's effect on a market: a listing's C carries the share it resolved. The
book logs 26 events.

### 4.3 What each call logs, in order

| Call | Logs |
| --- | --- |
| the book's constructor | FeeRecipientSet, GlobalFeeFloorSet (the floor it is born with, 0 included) |
| place | Placed (the current version's key) |
| cancel | [Claimed if it had fills], Cancelled (a fully filled order: Claimed with nothing open, then Cancelled with amount 0); the order's version's key |
| claim | Claimed (the order's version's key) |
| modify | [Claimed if it had fills], Modified (an order kept at its tick and open amount: Claimed, then Modified with the same tick and amount); the current version's key |
| multicall | [per TAKE op, in order: Take if it filled, then a REST's Placed if it rested], Ops (one event for the whole stream, its TAKE ops in it; no Placed, Claimed, ... for the other ops; none for a stream of TAKE ops alone) |
| take, takeAndPay | Take (the tagged version's key, the caller as taker; only if the walk filled anything) |
| takeThenRest | [Take (the fills' version's key) if anything filled], [Placed (the current version's key) if it rested] |
| manageBatchSubs (any kind) | BatchUpdated (one, the slot's version's key; no Claimed, Cancelled or pot event) |
| settlePositionToAddress | an order (bit 205 clear): claim's or cancel's events; a batch slot (bit 205 set): BatchUpdated as manageBatchSubs's claim or cancel. The release is the token's Transfer from the book to `to`, not an account credit |
| listMarketQuote | MarketListed (C at version 1), [PoolWarmed(id << 16 \| 1, 0, n) when n > 0] (no event records the fee paid: it is `listingFee` at that moment) |
| setMarketFee | MarketConfigSet(id, version, C), [PoolWarmed(id << 16 \| version, 0, n) when n > 0] |
| setMarketMakerShare / setGlobalMakerShare / setPairMakerShare / setGlobalFeeFloor / setPairFeeFloor | MarketConfigSet / GlobalMakerShareSet / PairMakerShareSet or PairMakerShareLifted / GlobalFeeFloorSet / PairFeeFloorSet or PairFeeFloorLifted (nothing per market for the global and pair setters) |
| warmPool | PoolWarmed (the current version's key) |
| deposit / withdraw / withdrawTo | Deposit / Withdraw |
| collectFees(token), collectFees(address(0)) | FeesCollected |
| setFeeRecipient / setCurrentListingFee | FeeRecipientSet / ListingFeeSet |
| transferOwnership / acceptOwnership | OwnerProposed / OwnerSet |

An owner call a sentinel runs (4.6) logs the same, from the book, inside the sentinel's `execute` transaction, followed
by the sentinel's `Executed`. Several in one transaction (an owner contract's batch, or one `execute` of several ops)
log in call order: a share then a fee change logs two MarketConfigSets, versions v + 1 and v + 2.

### 4.4 Take fills

`fills` mirrors the list: one `kind u8 | len u24 | records` per list segment that filled anything, in list order; len is
the records' length in bytes. A segment's records can outgrow its list bytes (an 8-byte entry fills a 9-byte record),
so the fills' length field is 3 bytes where the list's is 2.

- kind 0 (pool): records `pos u32 | q u8 | units u32` (9 bytes).
- kind 1 (batches): per group that filled anything, `maker 20 | slot u16 | n u8 | n x (index u8 | q u8 | units u32)`
  (23 + 6n bytes).

The book logs no empty segment and no empty group; every record fills at least one unit. A record's base amount is
`units x 10^q`, the q of the order it filled, and the records' amounts sum to baseAmount. **Parse rule**: read the
segments in order; they must end exactly at the fills' end with `count` (packed >> 8) records. Otherwise the take is
unparseable: the indexer applies none of it and flags the market for a resync from the chain (`orderWord`, both
`batchOf` words, under each version's C). Every record names an order of the Take's version. A fill is priced at its
order's tick at that moment (the event carries no per-fill quote): a pool record at the position's tick in the
indexer's state, a batch record at the sub-order's tick in the main word.

### 4.5 The router's events

For indexers that follow OloRouter (`docs/OLO_ROUTER.md`); the emitter is the router's address.

| Event | topic0 | Data |
| --- | --- | --- |
| `Swept(address indexed token, address indexed to, uint256 account, uint256 wallet)` | 0x8496dda4d04919fec296be83f4d7d178dafb7c0d3abe1553c092f1466e8f2928 | what left the router's book account and its wallet (token 0: native ETH, wallet only) for `to`, the book's fee recipient at the call; logged also at (0, 0). Anyone may sweep. The router has no owner and logs no ownership event |

A swap logs no router event, as a Uniswap router's swap does not (its pools log it): the book's logs and the tokens' do.
Its takes are Takes with the router as taker, topic 1 each take's version's market key. It pays by the core's CALLBACK
and `takeAndPay` (3): the payer's payment is the input token's `Transfer(payer, book, amount)` (native ETH: WETH's
`Deposit` to the router, then `Transfer(router, book)`), the output the output token's `Transfer(book, recipient,
amount)` (`unwrapOut`: to the router, then WETH's `Withdrawal` and the native transfer). A route's leftover given back
to its sender is the book's `Withdraw(router, token, sender, amount)`. A sweep's Swept follows its own
`Withdraw(router, token, to, account)`, the router's last withdrawal before it (none when `account` is 0): a
transaction may give a route's leftover back and then sweep the same token (a contract making both calls), and the
leftover's Withdraw is not the sweep's. No book log names the payer or the recipient: an
indexer that wants them reads the token Transfer logs of the transaction. A take of the router's moves its own book
account only on a route's hop that does not pay the payer or the recipient, which no log says either: the router's
account is read from the chain (5.2: every account is). Between transactions it holds what routes kept less what was
swept (only the router credits its own account, and it owns no orders); its wallet holds only what was sent to it by
mistake.

A route's FLIPS hop (OLO_ROUTER.md, Flips) calls Flip to Make strategies before its take. A flip's book logs are the
clone's (the maker), in the same transaction and before the hop's `Take`, and they change the book's state as any
claim, modify, place and cancel do: the filled leg's `Claimed` and the other leg's `Modified` (a leg that rests), or the
filled leg's `Claimed` and the other leg's `Placed` (an empty leg rested again); a pair of an older version moved into
the current one logs its legs' `Cancelled` in the older version, then their `Placed` in the current one. The strategy
logs, from its own address (not the book's or the router's), after the book logs of the leg it describes:

| Event | topic0 | Data |
| --- | --- | --- |
| `Flipped(address indexed caller, uint32 indexed pairId, uint256 leg)` | 0x0ec7138e88e68ca5b520eee64b1a9486e8ba2e0fd025abdb339d15070783429a | caller: who called `flip` (the router, for a FLIPS hop); pairId: the pair; leg: the leg the flip grew (its stored amount larger than before: a leg modified only to pay its own fills is not logged), its tick 0-25, a bid 26, its amount stored 27-138 (base wei, below 2^112), its position 144-175, the market's id 176-207, the version it rests in 208-223 (the market's current one), the version its fills came from 224-239 (the same, or an older one a moved pair came from). A flip that grows both legs logs two |
| `PairSet(uint32 indexed pairId, uint256 pair)` | 0x809a2afd0dd16c83fed1408d710e835175f9ce9df58e16776bce74b78bc171b2 | a pair hosted, amended, relocated (`relocatePair`: its empty legs given new positions, logged before the flip it runs) or moved (a leg rested past a busy position, or the pair moved into the current version, by a flip or the owner's `relocatePair`): bidPos 0-31, askPos 32-63, bidTick 64-89, askTick 90-115, the market's id 176-207, its version 208-223 (the pair's from then on) |
| `PairCancelled(uint32 indexed pairId, uint256 pair)` | 0xde1e1325b6b53d85fff35c805511080fbe803a603595f834cf4cf945bf8a9bfe | a pair cancelled, both legs (their `Cancelled` logged before it): the word as `PairSet`'s, the pair as it was, in the version it was cancelled in (a pair a flip moved since the owner read it is followed into the current version; an id live nowhere is skipped and logs nothing) |

A flip with nothing to flip logs nothing. The book's state never depends on these logs; an indexer that links a filled
order to its rest reads them. A pair's leg is the clone's order at the leg's position, on its side,
at its tick, in a position the strategy last rested a leg of that pair in: the last of the pair logs above to rest an
order in a position (a `PairSet` after the leg's `Placed` in hosting, amending, relocating or moving, a `Flipped` after
an empty leg's `Placed`) names the pair the position belongs to (the strategy's `legPairOf(c, pos)`), so two pairs whose
words name one position never share its order. The position stays that pair's once the leg there is gone: an order the
clone rests there later outside the strategy (no pair log follows it), on that side at that tick, is the pair's leg to
the strategy, and an indexer that follows the strategy links it so (BROKER_HOSTING.md, "Known issue: a leg is bound by
its position, not by its order"). The strategy and its factories log, besides:

| Event | topic0 | Data |
| --- | --- | --- |
| `BrokerCreated(address indexed owner, address indexed broker)` | 0x82e236eed06c342a7b36699a4d41811b412ac571be337ec29dd1b0573187ed61 | the BrokerFactory made a clone for `owner` (a FixedOwnerClone: its owner in its code). Only its factory's clones are genuine: an indexer starts from these |
| `StrategyCreated(address indexed owner, address indexed broker, address indexed strategy)` | 0x27b29fd8831617ae32cc016e8e7b6f137c66cffd9bd505cd913acc6c0eeb8449 | the FlipStrategyFactory made a strategy for `broker` (at most one per clone; `create` by the clone's owner, or a module of the BrokerFactory's `createWith`). The factory accepts any contract claiming to be a clone: count a strategy only when `broker` is a BrokerCreated clone |
| `Initialized(address indexed owner, address indexed broker)` | 0x3cd5ec01b1ae7cfec6ca1863e2cd6aa25d6d1702825803ff2b7cc95010fffdc2 | the strategy's one initialization, from its factory |
| `PolicySet((bool enabled, uint112 minEligibleFilled) policy)` | 0x93fc2589905b129a20b6fbe7511e20c5e14436885e56ffe7c9d5093b63fae0a5 | the strategy's policy, at its creation (when configured) and at each `setPolicy` |

The Broker clone's own events (delegates, pulls, bulk runs, transfers) are BROKER_HOSTING.md's.

### 4.6 The sentinel (not part of the book's state)

`OloSentinel` (the core's `sentinel/OloSentinel.sol`) is the book's owner in a deployment that hands the book to one
(DEPLOY_OLO.md): `transferOwnership(sentinel)` logs the book's OwnerProposed(sentinel), and `acceptBookOwnership()` (a
call to the sentinel, by anyone) the book's OwnerSet(sentinel). From then on every owner call is an **op**: the exact
calldata the book (or, for the sentinel's own settings, the sentinel) receives, scheduled by the admin and run a delay
later in an `execute` transaction to the sentinel, which calls the book. The book's logs of it are as in 4.3, from the
book: a reader of transactions to the book does not see the call, a reader of the book's logs does. **The book's
state never depends on the sentinel**: OloIndexer and the SDK's reducer index the book alone, whose owner (`owner()`,
OwnerSet) is the sentinel's address; an indexer that also follows the sentinel's ops and settings reads them from
the sentinel's address, apart from the book's state. This section is what an indexer of the sentinel needs.

Events, from the sentinel's address:

| Event | topic0 | Data |
| --- | --- | --- |
| `Scheduled(bytes32 indexed key, uint256 eta, bytes op)` | 0x57ea40c98f2a8f6e0a778179eed2e6fa403f3c13c9dcae1b65ef18c33678bcb0 | eta: the time from which the op may run; op: its calldata in full |
| `Executed(bytes32 indexed key, bytes op)` | 0xda66fcfe5711520a570ced34d4cdebbe652fe74713bf2bc9db4ba54357e5a96f | the op run; the target's logs of it come first, in the same transaction |
| `Cancelled(bytes32 indexed key, address indexed by)` | 0x37f7fee84bd656bac1447df96e3014d8a7e8352e960e827b202efad2f908ecd3 | by: the admin or the guardian (not the book's Cancelled: another signature, another emitter) |
| `DelaySet(uint256 delay)` | 0x63e09f16584208fba1fc7ff64c62b00f07bec177c0d97ca6689891b1e77a35c7 | seconds: at the deployment and by a `setDelay` op |
| `GuardianSet(address indexed guardian)` | 0xe6c09ffe4572dc9ceaa5ddde4ae41befa655d6fdfe8052077af0970f700e942e | zero: none; at the deployment and by a `setGuardian` op |
| `AdminProposed(address indexed pending)` | 0xb3d02be8fd3137ed4e02f614411f33344a12a6cb02fbf05ef25c809be1c04e77 | by a `transferAdmin` op (zero withdraws a proposal) |
| `AdminSet(address indexed admin)` | 0x8fe72c3e0020beb3234e76ae6676fa576fbfcae600af1c4fea44784cf0db329c | at the deployment and by `acceptAdmin` |

The constructor `(book, admin, guardian, delay)` refuses a zero book or admin (ZeroAddress) and a delay outside 1 to 30
days (BadDelay), then logs AdminSet, GuardianSet, DelaySet. It does not check the book.

**Ops and keys.** Thirteen selectors, each op decoded strictly (exactly its words, each within its type: a fee 24
bits, positionsToWarm 64, a market share 48, a pair floor 32, a pair share 40, a bool 1, an address 160, the global floor
32, the global share 24, the listing fee 80; a market id and a delay any uint256), else MalformedOp, and any other
selector UnknownOp(selector) (fewer than 4 bytes: UnknownOp(0)). To the book: setMarketFee 0xfe317271,
setMarketMakerShare 0xfb8d7721, setGlobalFeeFloor 0xf4ea73bb, setGlobalMakerShare 0xf461c1f5, setPairFeeFloor
0xffacda61, setPairMakerShare 0xf7f5cbd8, setCurrentListingFee 0xf544fbde, setFeeRecipient 0xe74b981b,
setProprietaryListingAllowed 0xfb9a4cdb, transferOwnership 0xf2fde38b; to the sentinel: setDelay 0xe177246e,
setGuardian 0x8a0dac4a, transferAdmin 0x75829def. An op's **key** is the setting it changes:
`keccak256(abi.encode(selector, marketId))` for a market's fee and its share (two keys a market, any id, listed or
not), `keccak256(abi.encode(selector, token0, token1))` for a pair's floor and its share (the tokens sorted, either
order in the op; a set and a lift share the key), `keccak256(abi.encode(selector, lister))` for a lister's right to
list proprietary markets (an allow and a stop share the key), `keccak256(abi.encode(selector))` for the global
settings, transferOwnership and the sentinel's three. `keyOf(op)` computes it. A key has at most one live op at a time
(KeyPending).

**Timing.** MIN_DELAY 1 day, MAX_DELAY 30 days, GRACE 7 days. An op scheduled at time t has `eta = t + delay` (the
delay then: a delay change reaches later schedules only) and runs while `eta <= now <= eta + GRACE` (NotReady before,
Expired after). An expired op frees its key, and the next Scheduled of the key overwrites it. **Stretches of
ownership.** `schedule` runs only while the sentinel owns the book (NotBookOwner otherwise). `acceptBookOwnership`
taking the book over from another owner (the book's OwnerSet(sentinel) with another owner before it) begins a new
stretch; accepting a `transferOwnership` op that named the sentinel itself begins none. Stretches are counted, not
timed: a round trip through another owner within one block is a new stretch too. An op scheduled in an earlier stretch is stale: it never runs (NotScheduled), cannot be
cancelled (NotScheduled), frees its key, and `pending(key)` reads `(0, 0)` for it. With the book's step a
market's fee and the global floor move at most 10,000 ppm a delay; a market's fee and share, two keys, may change in
one `execute` (the share first, 1.1). After a transferOwnership op runs, the proposed owner may accept at any time.

**Roles.** The admin schedules, executes and cancels; the guardian (zero: none) cancels any op but a setGuardian op
(NotCanceller). `cancel(ops)` names each op as scheduled (its Scheduled's `op`), as `execute` does, and stops it only
if its key holds that very op; anyone calls `acceptBookOwnership`; the admin changes by a `transferAdmin` op, then `acceptAdmin` by the
proposed admin. Refusals: schedule NotAdmin, NotBookOwner, per op UnknownOp or MalformedOp, KeyPending (two ops of one
key in one call: the second); execute NotAdmin, UnknownOp or MalformedOp, NotScheduled (no op of the key, another op,
or a stale one), NotReady, Expired, then the target's revert as it gave it (the whole call reverts and the op stays
scheduled); cancel NotCanceller (the sender), per op UnknownOp or MalformedOp, NotCanceller (the guardian on the
setGuardian key), NotScheduled (none, another op of the key, one expired, or a stale one).

**Pending ops.** Per key, a `Scheduled(key, eta, op)` is pending until an `Executed` or a `Cancelled` of the key
follows it, until the clock passes `eta + 7 days` (expired: no event), or until the sentinel's stretch of ownership it
was scheduled in ends with a takeover (stale: no sentinel event; the book's OwnerSet(sentinel) after another owner
starts the next stretch); a later Scheduled of the key is a new op. So the pending ops are the Scheduled less the
Executed and Cancelled, less the expired, less those logged before the takeover that began the current stretch (in log
order: one logged earlier in that takeover's block is stale too).
`pending(key)` returns `(keccak256(op), eta)` of the key's last op, `(0, 0)` once it ran, was cancelled or went stale:
it confirms an op and its eta, not that it has not expired (compare `eta + GRACE` with the time). An op is decoded by
its selector (the book's setters' ABI, 1.1 and 1.7): it may name a market not listed yet, and runs only if the book
takes it then. A nonzero `book.pendingOwner()` is a handover in progress.

## 5. The indexer state machine

### 5.1 State

Per book: owner, pendingOwner, feeRecipient, the global maker share and `listingFee` (seeded per 4), the global fee
floor (from the constructor's GlobalFeeFloorSet on) and `nativeFees`, the listing fees paid since the last
`collectFees(address(0))` (it pays out the whole balance, ETH forced in included).

Per pair (its two addresses sorted): its floor and share, each set or not (1.7).

Per marketId: K and its fields (baseId, quoteId, spacing, minQuote), the base and quote addresses, its current version,
and per version its C (the share and the fee are each version's): version 1's from MarketListed, every later one's from
its MarketConfigSet. An older version is needed while any of its orders or slots is live or holds unsettled fills; one
with nothing left keeps only its C.

Per position (marketId, version, pos): `tick, q, openUnits, filledUnits, isBid, owner, used, ended, incarnation`. A
position is **live** iff openUnits + filledUnits > 0. `used` is true once the position is warmed or written; it never
goes back. `ended` is set by Cancelled and by a Claimed that leaves openUnits = 0, and cleared by Placed and Modified.
The rebuilt word is

  `(ended ? 0 : tick | q << 26) | openUnits << 33 | filledUnits << 63 | isBid << 93 | used << 94 | owner << 96`

where a merely warmed position is exactly `1 << 94` (isBid false, owner 0).

Per batch slot (marketId, version, maker, slot): its two words, main W and settlement B (0 until the first BatchUpdated:
a never-written slot reads 0), which are the slot's rebuilt words themselves, and per index i (0-3) the current
`incarnation` (5.3) and `queueOrdinal` (7).

Per token: the fee pot (5.5; only quote tokens of some market ever grow one).

### 5.2 Transitions

Apply logs in (block, logIndex) order. For each:

- **MarketListed** (marketId, base, quote, C): create the market: K, its tokens, its version 1 with C (its share and
  fee), version 1 current; register the two tokens per 1.3; `nativeFees += listingFee` (the fee in force at that log:
  every listing pays it). Structure (1.1): a new id, C's id the event's, version 1. A listing met its floor and its
  share is its pair's when set, else the global share (1.7): a check.
- **MarketConfigSet** (marketId, version, C): the market's next version: check the structure (a listed market, `version
  == current + 1`, C's version field the event's, C's K and id the market's), then store the version's C and make it
  current. The versions before keep their C, positions and slots. Every other check is the book's and is not repeated
  here: the SDK's reducer checks the structure only, OloIndexer also that exactly one of the fee and the
  share moved, the fee within 10,000 ppm of the version before and both within their bounds (1.1).
- **ListingFeeSet**: `listingFee = fee`. **GlobalMakerShareSet**, **GlobalFeeFloorSet**: the book's global share and
  floor (the first GlobalFeeFloorSet, the constructor's, right after its FeeRecipientSet, is the floor the book is born
  with). **PairMakerShareSet**, **PairMakerShareLifted**, **PairFeeFloorSet**, **PairFeeFloorLifted**: the pair's share
  or floor set (0 included) or lifted, the other kept. None of these change a listed market.
- **PoolWarmed** (market key, from, n): for i in 0 .. n - 1, position (from + i) mod 2^32 of the version the key names:
  `used = true` (nothing else changes; a range that passes 2^32 wraps to position 0, so store it as two ranges). A
  listing's names version 1, a setMarketFee's the version it made, warmPool's the current one.
- **Placed** (market key, pos, tick, isBid, q, amount, maker): units = amount / 10^q (amount is a whole number of
  units); the key's version is the market's current one (a rest in another version is an inconsistency: resync); the
  position of that version becomes a fresh order: `tick, q, openUnits = units, filledUnits = 0, isBid, owner = maker,
  used = true, ended = false`, `incarnation += 1`. Its escrow leaves the maker: an ask `amount` base, a bid
  `quoteUp(amount, tick)`.
- **Cancelled** (market key, pos): in any version; settles whatever is filled (5.4 at the version's fee and share, the
  pot 5.5; in a `cancel` call the preceding Claimed already did and left filledUnits = 0), refunds the open amount (an
  ask `open x 10^q` base, a bid `quoteDown(open x 10^q, tick)`), then `openUnits = 0, filledUnits = 0, ended = true`.
  Its amount is the open amount refunded.
- **Claimed** (market key, pos, amount): in any version; settles the filled units (5.4, 5.5): `filledUnits = 0`; if
  openUnits = 0, `ended = true`. Its amount is `filledUnits x 10^q`, its data amount the proceeds without the part.
- **Modified** (market key, pos, newTick, q, amount, oldTick): the key's version is the current one; settles the filled
  units as Claimed (in a `modify` call the preceding Claimed already did), moves the escrow's difference (an ask's base
  `open - amount`, a bid's quote `quoteDown(open, oldTick) - quoteUp(amount, newTick)`, open in base wei, either may be
  negative; none when the order is kept: `newTick == oldTick` and `amount == open`, which needs fills, so a Claimed
  precedes it), then `tick = newTick, q, openUnits = amount / 10^q, filledUnits = 0, ended = false`; side and owner
  kept. The same order continues (same incarnation), also after the preceding Claimed ended it for a moment. A kept
  order's q can change (the new word is the open amount's `toUnits`): take q from the event.
- **Ops** (maker, stream): parse the header: each word a K (bits 174-223 zero: the market's version current at this log;
  a K no listed market has is no market) or a C (its own version, by `C >> 208`; one that is no version's C names
  nothing); only the words an op uses must name a market's version. Then each op in order: PLACE as Placed (its pos as
  logged: where it landed; `toUnits(amount)` gives its q and units), CANCEL as Cancelled, CLAIM as Claimed, MODIFY as
  Modified (`toUnits(newAmount)`; kept with fills, as `modify`), each in its word's version and settling the order's
  filled units when it had some (one op at a time: each its own fee part and pot share, at the order's version's; no
  Claimed is logged inside a stream); PLACE and MODIFY only in the current version (under a C of another version an
  inconsistency); DEPOSIT and WITHDRAW (21 bytes, a u32 id) change the maker's (maker, tokenId) balance only. The TAKE
  ops leading the stream are skipped (29 bytes and the list's length, bytes 27-28): their Take and a REST's Placed,
  logged before this event, were applied as they came.
- **Take** (market key, buyBase, fills, parsed per 4.4): any version of the market (an older one's orders fill at its
  fee); for each record in order, in that version:
  - pool `(pos, q, units)`: require the position live (not ended), on the consumed side (`isBid != buyBase`), the
    record's q == the position's q and units <= openUnits; then `openUnits -= units, filledUnits += units`, priced at
    the position's tick.
  - batch `(maker, slot, i, q, units)`: require i < 4, sub-order i's side the consumed side (D_i, bit 246 + i of W,
    `!= buyBase`: a buy consumes asks, D_i 0), q == sub-order i's q and units <= its open units; then `open_i -= units`
    in W only (S keeps base_i), priced at the sub-order's tick.
  - the records' `Σ units x 10^q` must equal baseAmount, and quote and fee must be the exact sum's at the version's
    feePpm (3, 5.6); a record that fails a check is an unparseable take (4.4).
- **BatchUpdated** (maker, packed, word, set): kind, acted, slot and the market key from packed (every bit outside the
  fields zero, kind <= 4): the slot is `(marketId, version, maker, slot)`. W, B = the slot's words (0 if unseen). S, K
  and R from the table of 3 on W, B and acted: post R = acted (`liveMask(W) == 0`); replace S = `liveMask(W)`, R =
  acted; modify S = `acted & liveMask(W)`, R = acted; cancel S = acted (`acted ⊆ liveMask(W)`, nonzero); claim K = acted
  (`acted == filledMask(W, B)`, nonzero). Price S and K each on its sub-order's side in W (D_i of W) at W's sub-orders
  and B's bases, and R each on the event word's side (D_i of word) at the event word's sub-orders, each sub-order
  rounded alone (3, 5.4) at the version's fee: `F = Σ fee_i`, `part = floor(F x share / 10,000)` at the version's
  share, the quote token's pot `+= F - part`, the maker's flows `quoteIn + part - quoteOut` (quote) and `baseIn -
  baseOut` (base). The expected words: the main word starts at `USED | the event word's side bits` (post, replace) or
  W, the settlement word at USED (a post, or a replace with `liveMask(W) == 0`) or B; per index in S ∪ K ∪ R: S ->
  sub-order 0 and D_i 0, base left; K -> base_i := open_i, sub-order 0 and D_i 0 if its open is 0 (base left); R -> the
  event word's sub-order i and D_i, base_i := its units. Check: a sub-order neither emptied nor rested keeps its side;
  every rested sub-order is on a maker tick, at least one unit and worth minQuote at its tick, and a modify's differs
  from W's sub-order in tick, stored amount or side unless that sub-order had fills (`base_i != open_i`: one of the same
  tick, stored amount and side is kept, and a kept bid adds `quoteUp(stored, t) - quoteDown(stored, t)` to quoteIn,
  3); a post, replace or modify is in the current version (a cancel or claim in any); the event's word has USED set;
  the expected main word equals the event's word, and the expected settlement word equals the event's set **at the
  indices live in the expected main word** (the other bases are left over, 2). Then W := word, B := set. History (5.3)
  and queue ordinals (7) follow.
- **FeesCollected** (token): the pot of that token = 0. Token 0 (`collectFees(address(0))`): `nativeFees = 0` (its
  amount is at least the indexer's total, equal unless ETH was forced into the book; never a deposit, as the book is
  never deployed where the native currency is also a token).
- **Deposit / Withdraw**: the (user, token) balance changes by the amount (a Withdraw pays its `to` wallet: the caller
  for `withdraw`); the other flows (escrow, fills, settles) move balances without a balance event: derive them per 5.4
  or read them from the chain.
- **FeeRecipientSet, OwnerProposed, OwnerSet**: the book's settings.

These transitions rebuild every position word exactly (`orderWord`, under its version's C), every slot's main word
exactly and its settlement word at its live indices (`batchOf`; exactly when the event's set is kept whole), each
market's current C (`configOf`, the registry word), every fee pot (`balanceOf(tokenId, address(0))`) and the native
total (`eth_getBalance(book)`, equal when nothing was forced in).

### 5.3 Order lifecycle (for history and UIs)

Amounts in base wei (units x 10^q of the order's q). A pool order's statuses:

| Status | Condition |
| --- | --- |
| OPEN | open > 0, never filled |
| PARTIALLY_FILLED | open > 0, filled before (claimed or not) |
| FILLED | open = 0, filled > 0: fully filled, waiting for a claim |
| CLAIMED | ended by a claim with nothing open: a `claim` or a multicall CLAIM |
| CANCELLED | ended by a cancel: `Cancelled` or a multicall CANCEL, a cancel of a fully filled order included (`cancel` logs Claimed with nothing open, then Cancelled with 0: the Cancelled decides) |

A Modified moves an order back to OPEN (never filled) or PARTIALLY_FILLED, one the Claimed of the same `modify` call
ended for a moment included. Keep the original tick and amount, the cumulative filled amount, the claimed amount (a
cancel adds the filled amount it settled), and a modification count.

Pool order: one incarnation of a position, `(marketId, version, pos, n)`. Batch order: one incarnation of (marketId,
version, maker, slot, index); n += 1 when a post or a replace rests at the index, or a modify rests at an empty index;
a modify of a live sub-order continues it (a modification). Its filled amount is `(base_i - open_i) x 10^q`, live
sub-orders only. Statuses:

| Status | Condition |
| --- | --- |
| OPEN | open > 0, never filled |
| PARTIALLY_FILLED | open > 0, filled before (claimed or not) |
| FILLED | open = 0, fills unpaid |
| SETTLED | ended after fills: settled (replace, cancel) with fills in total, or emptied by a claim |
| CANCELLED | ended by a settle with nothing ever filled |

### 5.4 What a maker is owed

- A pool order's settle (claim, cancel or modify with fills; a multicall CLAIM, CANCEL or MODIFY), f = filledUnits x
  10^q at tick t, feePpm and share its version's: `fee = feeDown(f, t, feePpm)`, `part = floor(fee x share /
  10,000)`. An ask is paid `quoteDown(f, t) + part` in quote; a bid `f` in base and `part` in quote. The pot gets `fee -
  part`. Claimed's amount is `quoteDown(f, t)` (an ask) or `f` (a bid).
- A pool order's open amount, o = openUnits x 10^q: a cancel refunds an ask `o` base, a bid `quoteDown(o, t)` quote. A
  modify to `stored` at newTick moves only the difference, on top of its fills' settle: an ask's base `o - stored`, a
  bid's quote `quoteDown(o, t) - quoteUp(stored, newTick)` (either may be negative: a debit). A modify that keeps the
  order (newTick == t, stored == o, fills to pay) moves no escrow: an ask is paid `quoteDown(f, t) + part` quote, a bid
  `f` base and `part` quote, as a claim pays (a multicall MODIFY the same).
- A batch operation, per operation, not per order: per sub-order paid (S or K) with `fills_i = (base_i - open_i) x
  10^q_i` at tick t_i, its proceeds `quoteDown(fills_i, t_i)` quote (an ask) or `fills_i` base (a bid) and its fee
  `feeDown(fills_i, t_i, feePpm)`, each floored alone; per sub-order settled (S) its refund, an ask's `open_i x 10^q_i`
  base or a bid's `quoteDown(open_i x 10^q_i, t_i)` quote; per sub-order rested (R) its escrow, an ask's `stored` base
  or a bid's `quoteUp(stored, t)` quote; per kept bid sub-order the give-back `quoteUp(stored, t) - quoteDown(stored,
  t)` (0 or 1 wei: its refund and escrow cancel); one `part = floor((Σ fee_i) x share / 10,000)` for the call, fee and
  share the slot's version's. The
  maker's quote flow is the quote proceeds, refunds and give-backs plus part less the quote escrow, its base flow the
  base proceeds and refunds less the base escrow (3).
- The fee and the share are the order's version's, fixed for the order's life: a later fee or share change makes a new
  version and reaches no order resting before it. A claimable amount shown before a settle is exact. A version at a
  share of 0 (a listing at the global share a book deploys at, 1.7) pays its makers no part: the pot takes the whole
  fee.

Worked (6/6 decimals, 50 ppm, share 0, a bid of 10,000,001 at P 0.999997 escrowed `quoteUp` = 9,999,971 from the
wallet, sold 4,000,000: open 6,000,001, fee `feeDown` = 199): a modify to (that tick, 6,000,001) at flags 0 by a maker
whose quote account is empty pays base 4,000,000 to the account and quote 0, the pot 199; the order rests on at
6,000,001, filled 0. The same bid modified to 3,000,001 there is changed: its quote flow is `part + 5,999,982 -
2,999,992`, 2,999,990 at share 0 and 3,000,189 at 10,000 (part 199). A batch modify keeping such a bid sub-order
refunds `quoteDown(6,000,001)` = 5,999,982, escrows `quoteUp` = 5,999,983 and gives back 1: no escrow moves.

### 5.5 The fee pot

The protocol's pot of a quote token grows by `fee - part` (5.4) at every settle that pays fills: `claim`, `cancel` and
`modify` with fills (each op of a multicall on its own, CANCEL included; a modify that keeps its order too) and a
BatchUpdated that pays fills (a claim, cancel, replace or modify), by `F - part`: F the sum of each paid sub-order's
floored fee, the part floored once on that sum. At a share of 0 the pot takes the whole fee. A take's fills write no pot
(the Take's fee is held whole until the makers settle). `FeesCollected` empties it. Pots are per quote token across
markets: a one-market indexer cannot compute them and reads them from the chain. A pot holds up to 2^255 - 1, so a
settle's fee always has somewhere to go. The listing fees are native currency and no pot: they are `nativeFees` (5.1,
5.2).

### 5.6 Rounding

Base amounts are exact. Quote amounts round in the book's favour, each once per operation:

| Amount | Rounding |
| --- | --- |
| A take's quote, a buy (paid) | `ceil` of the exact sum, once per take |
| A take's quote, a sell (received) | `floor` of the exact sum, once per take |
| A take's fee | `ceil(exact sum x feePpm / 10^6)`, once per take, either side |
| A bid's escrow (place, the rest of takeThenRest, multicall PLACE, the new amount of a modify) | `quoteUp(stored, t)` per order (a modify that keeps the order moves none) |
| A batch sub-order's bid escrow (post, replace, modify) | `quoteUp(stored, t)` per sub-order (a kept one's rounding given back) |
| An ask's proceeds, a bid's refund (claim, cancel, modify; a batch sub-order's too) | `quoteDown`, per order or sub-order |
| A settle's fee | `feeDown(filled, t, feePpm)` per order or sub-order |
| The maker's part | `floor(fee x share / 10,000)`: per pool settle, once on a batch operation's summed fee |
| A fill's display quote (a record) | `floor(units x 10^q x P)`; a take's records sum to at most its quote and within count + 1 wei below it |

The wei the roundings keep stay in the book and are nobody's (a few an operation). A take of several orders pays at most
one wei of rounding on the quote and one on the fee, however many orders it filled; two takes of the same orders can
round to a wei more.

### 5.7 Starting later than the listing

Storage cannot be enumerated (positions are 2^32 sparse slots per version, batch slots are keyed by maker), so the state
is exact only when the logs are applied from the book's deployment (all markets) or the market's listing block (one
market; find it with MarketListed, topic 1 = marketId). An indexer that starts at a later block B needs a seed: a
snapshot at B - 1 (from a subgraph queried at block B - 1, or a snapshot file), plus the book's settings
(`listingFeeCurrent()` among them), the fee pots and the native balance by eth_call at B - 1. Storage holds only each
market's current C (`configOf`, the registry word) and its listing word: the older versions' Cs come from the
MarketListed and MarketConfigSet logs (topic 1 = marketId), or from the snapshot; the global share and floor from
`pairDefaultsOf` of any pair (or slots 1 and 2), not the pair words (a mapping by address: known from the Pair* events
since the deployment, or read one pair at a time with `pairDefaultsOf(base, quote)`; a listing's share or floor check
after a mid-history seed reads that at the listing's block - 1, or takes its C's share as given). Without a seed it runs
in a flagged partial mode in which only orders touched from B on are known. A touched position seeds from `orderWord`
under its version's C (its q is in the word), a touched slot from both `batchOf` words, with their history and queue
ordinals unknown (7). Every read "at block X" is historical state: it needs an archive node, or the indexer starts from
the deployment, or from a fromBlock the user gives.

## 6. Off-chain conventions

- **Picking a position** (pool place): any free position of the market's current version. Cheapest are `used` ones (a
  dead or warmed word: a rewrite instead of a fresh 20k write); a new version starts with none (1.1). Pick one at random
  among the free used positions (the current version's warmed ranges from `PoolWarmed`, or dead ones), send up to 8
  probes (place takes at most 15, a takeThenRest rest 7), and on SlotBusy pick another. A maker that holds a live order
  at a position number in an older version can avoid that number in the current one, so its two orders keep apart in its
  own records. The landed position (and so the order id, 1.4) comes from the receipt's Placed (or Ops) log, or place's
  return.
- **Multicall streams**: at most 4 distinct token ids (a bid's claim touches its quote account too when its fee part is
  nonzero) and 255 words in a header; CLAIM only orders with fills; PLACE under K; CANCEL and CLAIM under the order's
  version's C (K reaches the current version only); batch operations are separate `manageBatchSubs` calls (one slot, one
  operation a call).
- **Maker prices**: snap to the market's spacing, bids down and asks up (`t - t % spacing`, plus spacing for an ask off
  it), and clamp up to 3,600,000 (and down to `66,599,999 - 66,599,999 % spacing`); a ladder even in ticks is not even
  in price across a decade boundary. **Maker sizes**: what will be stored is `toUnits(amount)`'s `units x 10^q`, and it
  must be worth minQuote at the tick (1.2); show the stored amount, and escrow (approve) an ask's stored base or a bid's
  `quoteUp(stored, t)`.
- **Batch slots**: a maker names fixed slots per ladder side and market (four levels a slot). `batchOf(C, maker, slot)`
  of the current version with liveMask 0 means post; otherwise modify (the levels that changed), replace (a new side, or
  most levels new), cancel or claim in place. A slot resting in an older version can only be cancelled or claimed there
  (its tag); its levels move by a cancel there and a post in the current version. The four amounts travel in the amount
  words, two a word (3); the calldata is always `selector | K | params | aw0 | aw1`.
- **Building a take**: a take fills one version: list that version's resting orders on the consumed side best price
  first (pool entries, at most 8,191 a segment; batch groups naming the sub-orders to fill, 3.1) and send K with that
  version's tag; another version's orders, at their own fee, take a take of their own. An entry's tick is the taker's
  bound there, the most a buy pays (the least a sell receives): its order fills at its own tick while that is the
  entry's or better. A plain or fill-or-kill take, and a router hop, names each order at the tick seen (with backups; a
  wider bound is an opt-in slippage), so every order it fills fills at a price the taker saw or better. A takeThenRest
  names its orders at its limit tick, the price its rest rests at: an order requoted worse but within the limit still
  fills, at its own tick, and what is not taken rests at the limit, in the current version. An order crossing the book
  (named first as a bonus) is named at its own tick everywhere. A stale entry costs gas, not money. Leave the taker's
  own orders out to avoid self-trades (the chain allows them).
  - **Base mode, exact base**: the walk fills E(A) <= A (3). Send the executable E: E(E) = E, it fills the same and
    stops earlier (an unread entry saves about 2.7k gas). E is non-decreasing in A. For an exact output X, send B' = the
    smallest amount with E(B') >= X: then E(B') = B', so it fills exactly and a strict FOK works; the over-buy is `B' -
    X`.
  - **Quote mode**: a buy's budget A pays at most A; its paid amount is a fixed point (sending it fills the same), so
    every budget from it up to A fills the same. A sell's received amount is not monotone in A by a wei here and there:
    for an exact quote output X, A' is the smallest budget whose walk receives at least X. A quote-mode walk that stops
    at a listed order with units left leaves less than that order's stop bound (3): a quote-mode take sent at a
    tolerance narrower than a unit reverts on any move of its orders (one taken in part, repriced, even for the taker),
    so send a buy's A with maxLeft the larger of `A - paid` and the list's largest stop bound. A quote-mode sell is not
    exact-out: its budget bounds the exact quote, so it can stop short of a target its rounded proceeds would reach
    exactly (by less than one unit's quote less the fee plus 2 wei, `c x (1 - f) + 2`), and a strict FOK (maxLeft 0) on
    a reachable target reverts. The walk reads every entry, so a book that moved leaves less than the stop bound of the
    cheapest listed order it passes with units left (the one it stops at, a finer absorber or a later backup alike). For
    an exact quote output X send the largest budget up to X plus the list's largest stop bound that fills as A' does,
    A_w, raised to X plus s_min, the smallest stop bound of the listed orders the walk at it leaves units of, where the
    raised walk still receives X (a sell receives `floor(Q) - ceil(Q x f)`, which can fall a wei as the budget grows)
    and costs little: it sells the same base (the units split differently) or receives no more past A_w's than a
    one-tick better price adds to A_w's fills (its next unit is finer than a tick of the trade). The quote is the walk
    at the budget sent, with maxLeft that budget less X: raised, it receives at least X while the order bounding s_min
    keeps units and its bound does not grow. A raise that would sell a coarser unit is not taken (a request with no
    residual keeps none); a book that moved so the walk sells such a unit less, like one where the listed orders run
    out, reverts FokNotFilled.
  - **FOK maxLeft** is a tolerance in the amount's unit: 0 for an executable base amount; `B' - X` for a base-mode
    over-request; a quote-mode take's as above. The book refuses (FokNotFilled) when more is left, i.e. when the listed
    orders ran out. 77 bits carry it: past 2^77 - 1 a caller tightens it to that while the expected left fits, else
    leaves FOK off and checks the returned amounts.
  - **Backups**: list more orders than needed after the ones the quote fills, in case the front ones move; a base-mode
    walk never reads them unless it needs them.
  - **Absorbers**: after the order a request stops in, list eligible orders of a smaller q (finer units), best price
    first within each q, in descending q: the residual below the coarse order's unit fills there. Keep one only if it
    lowers the residual. List order changes E.
  - **The AmountOverflow threshold**: a take reverts AmountOverflow when its exact sum at the lowest decade it reaches
    hits 2^235. Makers rest at decade 4 or above, so a take whose exact quote Q has `Q x 10^39 < 2^235` (Q below
    55,213,970,774,324,510,299,478,046,898,216.2 quote wei, about 5.52e31) never reverts so; above it, a maker whose ask
    a buy names can reprice to decade 4 and revert the buy (a denial: no funds move). Sells are not exposed (a bid
    repriced lower is skipped). Unreachable for 6-18 decimal quote tokens at real prices; a quote refuses beyond it.
  - **The quote** is the take's exact arithmetic (3; TakeRef's one-denominator form is the simplest port): a buy pays
    `ceil(Q) + ceil(Q x feePpm / 10^6)` for E base, a sell receives `floor(Q) - ceil(Q x feePpm / 10^6)` (SellBelowFee
    unless positive: with feePpm up to 1,000,000 only Q below 3 meets it). A take has no bound on its total: a caller who
    needs one (a minimum out, a maximum in) checks the returned amounts, sets FOK, or goes through OloRouter
    (`docs/OLO_ROUTER.md`).
  - Worked (6/6-decimal market, 50 ppm, an ask of 5e12 q 4 at tick 34,334,567 (P 2.34567), a bid of 5e12 q 4 at
    34,334,467; a unit is 1e4 wei; requests of 1,111,000):

    | Request | Book result | Executable form |
    | --- | --- | --- |
    | sell 1,111,000 base | (1,110,000, 2,602,452); quote 2,602,583, fee 131; 1,000 not pulled | E = 1,110,000 fills the same |
    | buy 1,111,000 base | (1,110,000, 2,603,825) | B' = 1,120,000 -> (1,120,000, 2,627,283); maxLeft 9,000 |
    | buy with 1,111,000 quote | (470,000, 1,102,521); 8,479 not pulled | 1,102,521 fills the same; sent with maxLeft 23,458 (the ask's stop bound) |
    | sell for 1,111,000 quote | (470,000, 1,101,938) | A' = 1,125,386 -> (480,000, 1,125,384); 1,125,385 sells 47 units; every budget up to 1,134,447 (X + the bid's stop bound 23,447) fills as A' does: sent with maxLeft 23,447 |

    With a q-0 ask of 5,000 at tick 34,334,568 listed after the q-4 ask, a buy of 1,111,000 base fills exactly
    (1,111,000, 2,606,171), and a quote-mode buy of 1,111,000 gets (473,614, 1,110,999).
- **takeThenRest** rests `toUnits(amount - filled)` at the limit when worth minQuote there; with `amount` above what the
  list was built to fill, the walk keeps filling listed orders, so the rest can be smaller than planned. Its fills are
  the tagged version's, its rest the current version's (send K). The limit must be a maker tick whenever anything
  remains (snap it before the call). From the wallet, approve the book for the fills' worst cost and the rest's escrow
  together: they are one pull.
- **Listings are permissionless**: anyone lists any pair, look-alike tokens included, and one pair can have several
  markets (fees, sigFigs or minQuote differ; a listing at a fee another market moved to is one more). Routers and UIs
  use a token allowlist (or a market id list, which keeps its markets through every version) and compare prices net of
  each version's fee.
- **Versions**: an older version keeps its orders and they fill at its own fee, so takes and router hops list them as a
  version of their own; its makers can only cancel and claim, so a market's price (its mid) comes from its current
  version's orders, an older version's only while the current one gives none. One book per market holds every version's
  orders at their ticks: a new version's order that crosses an older version's resting order crosses the market's book.
  A rest (place, takeThenRest, a batch post, a stream's PLACE) goes to the current version by K on its own. A maker
  moves pool orders with one stream [older C, K] (3.2) and batch slots with a cancel and a post.
- **Listing defaults**: `pairDefaultsOf(base, quote)` gives the floor a listing meets and the share it starts at, each
  with whether the pair's own or the global one applies; a book deploys at share 0 and at the floor its constructor
  names.
- **Crossed books** can exist (nothing on chain prevents a bid above an ask); UIs show them as they are.
- **Queue order**: section 7.
- **The owner**: a book owned by a sentinel (4.6) changes a fee, a share or a floor only a delay after the op's
  Scheduled; the book's own logs show each change when it runs.

## 7. Queue order of batch sub-orders

Orders at one tick and side of a market (every version's) are queued by `queueOrdinal`, oldest first. The chain keeps no
queue; this is the indexers' (the SDK's reducer and OloIndexer apply it alike). A batch sub-order's
ordinal is kept per `(marketId, version, maker, slot, index)`.

`ordinal(E, i) = blockNumber x 2^40 + logIndex x 2^16 + i`, i the sub-order index. For each BatchUpdated E with p =
sub-order i of the tracked main word before (fills applied), n = sub-order i of the event's word, R the rest set (3):

1. `n == 0`: the sub-order has no queue place (removed: a cancel, a replace without order i, a claim that emptied it).
2. `i ∉ R`: its ordinal unchanged (a claim, unnamed modify indices, every untouched index).
3. `i ∈ R`: keep its ordinal iff `p != 0`, the side is unchanged, `tick(n) == tick(p)` and the new stored amount is at
   most the open amount before (`open(n) x 10^q(n) <= open(p) x 10^q(p)`, base wei); else its ordinal :=
   `ordinal(E, i)`. The same for post, replace and modify: a sub-order the maker did not move to another tick or raise
   above its open amount keeps its place, whatever the call; a post (p empty), a side flip, a new tick, a raise (a fully
   filled one rested again included) takes `ordinal(E, i)`.
4. Take fills never change it. A sub-order with open 0 keeps its ordinal but is not in the book.

Ties (only between seeds): pool before batch, then (maker, slot, index). Seeds without history (a chain word, a snapshot
without ordinals): undefined is the oldest; an indexer from the book's deployment always has one. Identity is separate
(5.3): a replace that keeps a sub-order's place still starts a new incarnation, which inherits the ordinal. Pool orders
keep their own queue (the SDK's reducer keeps it too): a Modified resets an order's place when it moves the tick or
raises the stored amount above the open amount before it.


## Flash, the listing word and a 100% fee

`flash(token, amount, data)` credits the caller's account, calls `oloFlashCallback` on that caller with the lock open, and debits the account by `amount`. The debit is the repayment. A token transferred to the book is not a repayment and is not a balance. `Flash` is logged after the callback; the callback's own logs are the balance changes, and `Flash` itself moves none. The reference indexer counts it and changes no balance for it.

`marketIdGivenListingWord` returns the id stored under the listing parameters (tokens, spacing, minQuote, the proprietary bit, the fee the market was listed at). `OloListings.marketIdOf` packs that word the way `listMarketQuote` does. A fee change does not move the word.

A version may charge a taker fee of 1,000,000 ppm. A sell that would receive nothing at that fee reverts `SellBelowFee` and moves nothing. A proprietary listing is an ordinary `MarketListed` with bit 170 set, then `ProprietaryMarketListed`; `ProprietaryListerSet` records who may list one. The sentinel's `setProprietaryListingAllowed` op is not indexed (4.6).
