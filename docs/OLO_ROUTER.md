# OloRouter: wallet swaps on OloBook, paid by callback

`src/router/OloRouter.sol`, interface `src/router/IOloRouter.sol`; the book as integrators call it is the core's
`src/interfaces/IOloBook.sol` (in `lib/v1-core`), and OLO_INDEXING.md is the book's spec this page cites.
Of the core it imports `IOloBook`, `IOloPayCallback`, `MarketWord`, `TAG_CARRIED`, `C_QUOTE_ID` and `C_TOKEN_ID_MASK`
(`src/types/Market.sol`, to read a C's token ids the book's way and split it into the market's key and the version's
tag); of this repo, `OloParams`, `MarketKey` and `TokenOps`. The router has no owner.

## What it does

A wallet user swaps exact in or exact out, over one take or several, from one approval (or a permit) to the router,
with a deadline, native ETH in and out, the most it pays (`amountIn`) and the least the recipient receives
(`amountOut`). The route (market versions, take lists, amounts, tolerances) is built off chain, by the SDK, from the
indexed book; the router quotes nothing on chain.

The router never holds the user's tokens. It calls the book with the core's CALLBACK settlement and `takeAndPay`
(OLO_INDEXING 3): what a take pays, the book asks of the router by `oloPayCallback(token, amount)`, and the router
`transferFrom`s it from the payer straight to the book (the book checks its balance grew by exactly that); what a take
receives, the book pays straight to the recipient. A swap moves the same two transfers a wallet's own take does.

- **`swap`**: one take, `takeAndPay(K, list, params | WALLET | CALLBACK | tag, recipient)`. The common case: a pair
  with a market.
- **`swapRoute`**: hops in order, chained through the router's own book account. Each hop says where its input comes
  from and where its output goes, with two bits of its take word that the book does not read, as a Uniswap Universal
  Router command does with its `payerIsUser` and `recipient`: FROM_PAYER (the payer, by callback; else what earlier
  hops left in the router's account) and TO_RECIPIENT (the recipient; else the router's account, for a later hop). Two
  hops make a pair without a market; several FROM_PAYER | TO_RECIPIENT hops split one pair across versions or markets;
  hops into the account and one out of it merge a split.
- **FLIPS hops** (a third bit of a hop's take word): the hop runs flips before its take, so a taker takes a Flip to Make
  order's opposite in the same transaction that makes it ("Flips", below).

A swap names no token address: a take's C and side say what it pays (quote for a buy, base for a sell) and receives. It
is bounded by amountIn and amountOut on the book's own amounts, as Uniswap's V3 and V4 routers bound a swap by their
pools' (and only their V2 paths, whose pairs take fee-on-transfer input, measure the recipient): the callback pays
exactly what the book asks, which is what the take paid (the book refuses any other delivery), of one token (a route's
FROM_PAYER hops must pay one, `BadHop`), at most amountIn in all (`HopOverspent`); what the take delivered is the amount
the book sent to the recipient, at least amountOut (`InsufficientOutput`). A token that charges a fee on the book's
transfer out delivers less than that amount (Tokens). Native ETH out is no exception: the router itself receives the
WETH and unwraps the book's amount, the output known to be WETH by its registry id. A hop from the router's account
spends at most what earlier hops of the same route put there, so a swap never spends the router's standing balance.

An order fills whole units of 10^q base wei (OLO_INDEXING 1.2), so a request is rarely executable to the wei. The router
pulls only what the takes pay, so nothing of the input is left to refund or keep: an exact in sell of 1,111,000 base wei
into an order of q 4 pays 1,110,000, and the payer keeps the rest. An exact out buy over-buys to the next executable
amount, and the recipient receives all of it. What the router can be left with is only a route's intermediate token: of
that it keeps at most what the route signs per hop (`keep`), the rest going back to the sender. What it keeps is the
protocol's: anyone may sweep it to the book's fee recipient (`sweepToFees`).

One `swap`:

1. Checks the parameters (the order is under Interface) and takes the lock, recording the payer (msg.sender, or the
   router itself for native ETH).
2. Calls `takeAndPay` with WALLET | CALLBACK and the version's tag: the book walks the list, calls
   `oloPayCallback(input, paid)` once, and pays the output to the recipient (to the router for UNWRAP_OUT).
3. Requires what the take charged to be at most amountIn and what it delivered (the book's amount; with UNWRAP_OUT a
   WETH output, by its registry id, unwrapped and sent on as ETH) to be at least amountOut; sends unused native ETH back
   to msg.sender; releases the lock. Returns (charged, received).

One `swapRoute` runs its hops the same way (below, Routes), then gives back to the sender what the route left in the
router's account beyond each token's keep.

## Interface

The entries take packed words, so that a swap's call data is short: a `swap` of one order is 228 bytes (the book's own
`take` of it, 164), where named fields would take 420.

```solidity
interface IOloRouter {
    struct Permit {
        address token;     // the payer's input token, which the permit is for
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    event Swept(address indexed token, address indexed to, uint256 account, uint256 wallet);

    function swap(uint256 c, uint256 take, uint256 amounts, uint256 dest, bytes calldata list)
        external payable returns (uint256 charged, uint256 received);
    function swapRoute(uint256 amounts, uint256 dest, bytes calldata hops)
        external payable returns (uint256 charged, uint256 received);
    function swapWithPermit(uint256 c, uint256 take, uint256 amounts, uint256 dest, bytes calldata list,
        Permit calldata permit) external returns (uint256 charged, uint256 received);
    function swapRouteWithPermit(uint256 amounts, uint256 dest, bytes calldata hops, Permit calldata permit)
        external returns (uint256 charged, uint256 received);
    function sweepToFees(address token) external returns (uint256 account, uint256 wallet);
    function book() external view returns (address);
    function weth() external view returns (address);
    // IOloPayCallback: oloPayCallback(address token, uint256 amount), the book's alone
}
```

| Word | Layout |
| --- | --- |
| `c` | the C of the version whose orders the list names: the take gets its key K and its tag |
| `take` | the take's params word: buyBase 0 \| amount 1-112 (0: auto, the input source's amount; input-sized only) \| mode 113-120 (QUOTE, FOK) \| maxLeft 121-197; bits 198-205 the router's (a route hop's FROM_PAYER, 1 << 198, TO_RECIPIENT, 1 << 199, and FLIPS, 1 << 200; a swap's not read); bits 206-255 zero |
| `amounts` | amountIn (bits 0-127): the most the payer pays \| amountOut (bits 128-255): the least delivered |
| `dest` | the recipient (bits 0-159; 0: the sender, `msg.sender`) \| the deadline (bits 160-223, a unix time) \| UNWRAP_OUT (bit 255: deliver the output, WETH, as native ETH); bits 224-254 not read |
| `list` | the take list, orders of that version (OLO_INDEXING 3.1) |
| `hops` | each hop in order, packed: its C (32 bytes) \| its take (32) \| its keep (14 bytes, a uint112: the most the router keeps of this hop's output when the route leaves some of it) \| its list's length (2 bytes, a uint16) \| its list; with FLIPS, then the flips' count (1 byte) and 38 bytes a flip: its strategy (20) \| the pair's id (4, the `pos` field) \| `restPos` (4, not read by FlipStrategy) \| the probes (1) \| the byte offset in the list of the pool entry that names the leg the flip grows (2) \| the pair's version tag (7: its C's bits 174-223, 0 for the hop's own version); the last hop carries TO_RECIPIENT |

Native ETH in is msg.value == amountIn on a take whose input is WETH. Constructor `(address book, address weth)`: a book
without code (0 or a wallet) reverts `BadAddress`; `weth` 0 disables native ETH; a `weth` the book has not registered
yet reverts `WethNotListed` (the router keeps WETH's registry id, which its first listing gave it: deploy the router
after a market of WETH is listed); there is no owner. Every swap entry returns what the payer was charged and what the
swap delivered.

| Function | Selector |
| --- | --- |
| `swap(uint256,uint256,uint256,uint256,bytes)` | `0x08f82c1a` |
| `swapRoute(uint256,uint256,bytes)` | `0x5bf11e53` |
| `swapWithPermit(uint256,uint256,uint256,uint256,bytes,(address,uint256,uint256,uint8,bytes32,bytes32))` | `0x6762804e` |
| `swapRouteWithPermit(uint256,uint256,bytes,(address,uint256,uint256,uint8,bytes32,bytes32))` | `0x51479871` |
| `oloPayCallback(address,uint256)` | `0x449dd305` (the core's IOloPayCallback) |
| `sweepToFees(address)` | `0xd66951fd` (named so that it sorts after every swap entry: the dispatcher compares selectors in ascending order, and `sweep(address)`, `0x01681a62`, would cost each swap a comparison) |
| `book()`, `weth()` | `0x05a8da72`, `0x3fc8cef3` |

| Error | Selector | When |
| --- | --- | --- |
| `Locked()` | `0x0f2e5b6c` | a swap re-entered, or a sweep during a swap (a token hook, an ETH recipient) |
| `Expired()` | `0x203d82d8` | block.timestamp > the deadline |
| `NoHops()` | `0x1d5901ae` | a route with no hop |
| `SameToken()` | `0x201b580a` | a route whose FROM_PAYER hops pay the token its TO_RECIPIENT hops deliver |
| `BadRecipient()` | `0x67a2cc26` | the recipient is the router, the book or WETH (the book refuses itself as a recipient, and WETH keeps what it is sent); a router with weth 0 compares the recipient with the book in WETH's place, so a recipient of 0 is the sender there too |
| `BadUnwrap()` | `0x91729081` | UNWRAP_OUT on a router with weth 0, or on takes that delivered a nonzero amount of a token other than WETH (their output token's registry id is not WETH's; takes that delivered nothing pass, and amountOut decides) |
| `WethNotListed()` | `0x487ea473` | the constructor's `weth` has no registry id yet: no market of it is listed |
| `BadValue()` | `0x0bba69fb` | msg.value != 0 with weth 0 or amountIn != msg.value |
| `BadHop(i)` | `0xda604807` | take or hop i (a swap's is 0): a mode bit other than QUOTE and FOK, any of bits 206-255 set (the router writes the version's tag there), an auto amount whose mode is not its side's or of 2^112 or more; a FROM_PAYER hop paying another token than the route's first, a TO_RECIPIENT hop delivering another token than the route's first, a hop whose list (or flips) runs past the end of `hops`, a flip whose entry (8 bytes from its offset) runs past the hop's list; a route's last hop without TO_RECIPIENT |
| `HopOverspent(i)` | `0x421e4691` | take i paid more than its input's source held: what was left of amountIn, or what earlier hops left in the router's account |
| `InsufficientOutput(amountOut, minAmountOut)` | `0x2c19b8b8` | what the swap delivered is below amountOut |
| `InsufficientAllowance()` | `0x13be252b` | a permit entry: allowance(msg.sender, router) < amountIn after the permit |
| `NotWeth()` | `0xc11f59c5` | native ETH sent by anyone but WETH |
| `TokenCallFailed()` | `0x3f409f9a` | a token call failed or returned false, or a token with no code |
| `EthTransferFailed()` | `0x6d963f88` | an ETH send failed |
| `BadAddress()` | `0x32691b57` | the constructor's book has no code (0 or a wallet); the book's selector of the same name |
| `BadCallback()` | `0x6c25f7f8` | `oloPayCallback` from another than the book, outside a swap, or for another token than WETH in a swap paid in native ETH |

The book's own reverts (`FokNotFilled`, `ZeroSize`, `SellBelowFee`, `BadTakeList`, `FeeOnTransfer`, ...) bubble up
unchanged.

Order (normative): a permit entry first runs the permit (its result ignored), then `InsufficientAllowance`; a route
then `NoHops`; then `Locked`, `Expired`, `BadRecipient`, `BadValue`, `BadUnwrap`; each take in order (a hop's
`BadHop(i)` for its length, then for the token it pays and the token it delivers; `BadHop(i)` for its mode and tag bits,
then the auto rule; a FLIPS hop's flips in order (`BadHop(i)` for an entry past the list; a flip's own revert is not
the swap's); the take's own errors, the callback's `BadCallback` and token errors among them; `HopOverspent(i)`),
so an earlier take's error masks a later one's; a route's last hop's `BadHop`, then `SameToken`, then its refunds; the
delivery (with UNWRAP_OUT `BadUnwrap` when the takes delivered a nonzero amount of a token other than WETH, then the
ETH sent, `EthTransferFailed`), then `InsufficientOutput`. With UNWRAP_OUT the recipient is sent its ETH before amountOut
is checked: a swap that falls short still reverts whole, its recipient's code having run (checking first costs every
swap 21 gas, measured).

## Flips

A Flip to Make pair (BROKER_HOSTING.md, FlipStrategy) is two orders of a Broker clone, a bid leg and an ask leg, each
the other's flip-to order: when a leg fills, a FlipStrategy flips the fill into the other leg, by anyone's call, just in
time, by the taker that wants that leg. A FLIPS hop (bit 200 of its take word) carries, after its list, its flips: a
count, then for each the strategy, the pair's id (4 bytes, the `pos` field), a 4-byte `restPos` (not read by
FlipStrategy), the probes, the byte offset in the hop's list of the pool entry that names the leg (its position and the
tick the taker bounds it at), and the pair's version tag (7 bytes: its C's bits 174-223; 0 for the hop's own version).
Before the hop's take, the router calls each strategy's `flip(C, pos | tag << 206, restPos, probes)` in order, with the
hop's C. The strategy claims the filled leg's fills into the clone's book account and adds them to the other leg from
it (a modify of the leg where it rests, a place where it does not), and returns the leg it grew and its side:
`REST_KNOWN` (bit 32) | `REST_BID` (bit 33) for a bid | the position, or 0 when nothing flipped. When that leg is on the
side the hop takes (a sell's bids, a buy's asks), the router writes its position into the entry's 4 position bytes, in
its copy of the list, and runs the take: the take reaches the leg wherever the book put it (a leg rested again past a
busy position) and fills what is there, what rested before the flip included. A leg on the other side is not what the
entry meant (a stale taker's flip that finds the other leg's fill to flip back): the entry keeps the position the caller
named, where the leg it meant still rests. A pair's legs keep their positions unless a probe moved them, so a stale
taker's entry still names its leg. A FLIPS hop's legs grow and rest in the hop's version only: the strategy refuses a C
that is no longer current (`UnknownMarket`, BROKER_HOSTING.md, the pair's version), so a hop quoted before a fee or
share change skips its flips and takes in its own version, where the pairs it names were never flipped. The pairs it
flips may be of any version: a pair hosted before a fee or share change, a leg filled in its version, is flipped by a
hop of the current version that names its version's tag, which moves the pair into the current version (both legs
settled in their version and rested again, the fills added, in the hop's), so the hop's entry names the leg there.

A flip that reverts (the strategy disabled, the clone paused, its seat expired, every probe busy; a fill below the
policy's minimum is not a revert but nothing to flip) or returns fewer than two words is skipped: its entry stays as the list gave it,
the take moves on down the list, and amountOut decides the swap, as for any order another taker filled first. A hop
whose auto amount has nothing to spend runs neither its flips nor its take. A `swap`'s take word with FLIPS set reads no
flips (a swap's router bits are not read): a swap with flips is a route of one hop.

The strategy is the calldata's, and the router calls it on its sender's word, with every gas but the 1/64 the call
keeps, and only ever the one selector, `flip(uint256,uint256,uint32,uint8)` (`0xfb53d731`). Nothing it can do reaches
the swap's funds: it runs while the swap holds the lock (a swap or a sweep it starts reverts `Locked`), the pay callback
answers only the book, and the book asks only its own caller (a strategy that calls the book is asked itself); the
router decodes only the first word of what it returns (a strategy returning more makes its caller pay to copy it), and
a position it names only rewrites the entry's position, whose tick still bounds what the take fills there. The router
checks only that an entry's 8 bytes lie within the list: that `entry` is the start of a pool entry of a kind-0 segment is
the caller's to get right (an offset into a tick or a segment header would rewrite those bytes instead, and the caller's
amountOut alone would bound the take), as the SDK computes it (`poolEntryOffsets`). A taker's
tokens move only within amountIn and amountOut. The flips, the patch and the take's call are Solidity, but for one line
that finds the flips where the hop's list ends (ASSEMBLY.md): only a FLIPS hop runs them. A strategy that spends all
the gas it is given, or reverts with a large payload (the router copies what a failed call returns), fails the whole
swap rather than being skipped: name only strategies a FlipStrategyFactory made (its `strategyOf(broker)`), whose flip
is bounded.

Reading FLIPS is not free for other routes: each hop checks the bit, which costs a route of one hop 96, two hops 142,
two takes on two versions or markets 216, split then merge 248, `swapRouteWithPermit` 126 and `swapWithPermit` 30
(`swap` nothing). A separate FLIPS entry with a hop function of its own would spare every other route this, at the cost
of a second copy of the hop's code.

## Takes

A take is the C of one version of a market, the take's params word and the take list (OLO_INDEXING 1.1, 3, 3.1). The
router reads C's token ids the book's way (base at bits 0-31, quote at 32-63), splits C into the market's key K and
the version's tag (`tagCarried()`: C's bits 174-223 at 206-255), and calls the book with `params | tag`: the book fills
the listed orders of that version, at that version's fee. The current version and every older one are takes alike,
each at its own fee. A take naming a version that holds none of the listed orders fills nothing, as does K itself or a
C whose tag no version has: with FOK it reverts `FokNotFilled`, without it the take pays and receives nothing. A take's
input is quote for a buy (`params` bit 0) and base for a sell, its output the other.

- **Mode** (bits 113-120): QUOTE (0x02, the amount is quote wei) and FOK (0x80, fill-or-kill with maxLeft at bits
  121-197); every other mode bit is `BadHop(i)`. The router sets the take's settlement itself: WALLET | CALLBACK (0x09)
  for a take the payer pays, nothing for one paid from its own account.
- **Tag** (bits 206-255): zero; the router writes the version's tag there.
- **Explicit** (amount nonzero): passed as given, FOK and maxLeft as the SDK set them.
- **Auto** (amount 0): the router writes what the take's input source holds: what is left of amountIn for a swap's take
  or a FROM_PAYER hop, what earlier hops left of the input token in the router's account for any other hop. An auto take
  is input-sized: an auto sell is base mode, an auto buy quote mode (`BadHop(i)` else). A route's hop with nothing there
  is skipped (no take; a swap's take of 0 the book refuses, `ZeroSize`); 2^112 or more is `BadHop(i)`.

## Routes

`swapRoute` reads its hops from the packed `hops` (Interface) one after another, and keeps, in memory, what the route
holds of each token in the router's book account: a hop without
TO_RECIPIENT adds its output there, a hop without FROM_PAYER spends from there, and every take is checked against its
source (`HopOverspent`). A take from the payer is paid by callback and bounded by what is left of amountIn; one from the
router's account is a plain `take` on the router's accounts (a hop that also pays the recipient is `takeAndPay` with
nothing of CALLBACK). The last hop must carry TO_RECIPIENT: otherwise the recipient would receive nothing.

Every FROM_PAYER hop pays one token, the first one's input (another is `BadHop(i)`, before the take runs): amountIn and
the charge are in it. Every TO_RECIPIENT hop delivers one token, the first one's output (another is `BadHop(i)`): what
the route delivered is the sum of their outputs, as the book sent them. A route paying and delivering one token is
`SameToken`.

At the end, for each token the route holds, up to the largest keep among the hops that put it there stays in the
router's account and the rest goes back to msg.sender (`withdrawTo`). So the router keeps at most what the route
signed, of an intermediate token only (the input is never pulled beyond what the takes paid, the output goes to the
recipient), and nothing a route spends from the account is more than it put there.

| Shape | Hops |
| --- | --- |
| A pair without a market, A -> X -> B | [A -> X, FROM_PAYER, keep], [X -> B, TO_RECIPIENT, auto] |
| A split across versions or markets of A/B | [A -> B, FROM_PAYER \| TO_RECIPIENT, explicit], ..., [the same, auto: what is left of amountIn] |
| Split then merge: A -> X on two versions, then X -> B | [A -> X, FROM_PAYER, explicit, keep], [A -> X, FROM_PAYER, auto, keep], [X -> B, TO_RECIPIENT, auto] |
| One then a split: A -> X, then X -> B on two versions | [A -> X, FROM_PAYER, keep], [X -> B, TO_RECIPIENT, explicit], [X -> B, TO_RECIPIENT, auto] |


## Events

The router emits no event for a swap, as a Uniswap router does not: its pools do. Here the book does: one `Take` per
take, its taker the router, its topic 1 the market key of the take's version (id << 16 | version), its fills. The
payer's payment is the input token's `Transfer(payer, book, amount)` (for native ETH, WETH's `Deposit` to the router,
then `Transfer(router, book)`); the output is the output token's `Transfer(book, recipient, amount)` (with UNWRAP_OUT,
to the router, then WETH's `Withdrawal` and a native transfer). A route's leftover given back is the book's
`Withdraw(router, token, sender, amount)`. An indexer joins them by transaction.

`Swept(token, to, account, wallet)` (topic0 `0x8496dda4d04919fec296be83f4d7d178dafb7c0d3abe1553c092f1466e8f2928`)
logs every sweep, also at (0, 0), its `to` the book's fee recipient.

## No owner; the sweep

- The router has no owner and no admin entry: nothing about it can be changed after its deployment, and no key holds
  a power over it.
- So nothing can pause it either: a router found faulty is replaced, not fixed. The response is off chain: clients stop
  routing through its address and route through a new deployment (DEPLOY_OLO.md), and users revoke their approvals to
  the old one. Until they do, an approval to it is spent only by a swap its giver sends: the router pulls a payer's
  tokens only inside a swap that payer started, when the book calls back for that swap's input (`oloPayCallback`, the
  lock's payer; Safety), so revoking is a second guard, not the only one. OloFlashUncross, also ownerless, is replaced
  the same way, with nothing to revoke: no one approves it.
- `sweepToFees(token)`: anyone's call, never during a swap (`Locked`). The destination is always `book.feeRecipient()`,
  read at the call: on a book its OloSentinel owns, the fee recipient changes only by a sentinel op, announced a delay
  ahead, so what the router keeps reaches the protocol under the same rule as the book's fees. The book never has a
  fee recipient of 0 or itself (its `BadAddress`). A caller gains nothing by sweeping: the most it can do is pay the
  gas of moving the protocol's balance. token 0: the router's native ETH balance (wallet), account 0. Otherwise
  `account = book.balanceOf(book.tokenId(token), router)` (0 for a token the book never registered), withdrawn by
  `withdrawTo(token, account, to)` when nonzero, and `wallet = token.balanceOf(router)`, transferred when nonzero. Logs
  `Swept`; returns (account, wallet).
- Only the router credits its own book accounts (every book credit is to msg.sender, OLO_INDEXING 1.6) and it owns no
  orders, so between transactions its account of each token is what routes kept less what was swept; its wallet holds
  only what was sent to it.

## Tokens

- The payer approves the router (or signs a permit); the router never approves the book and never deposits. Its
  callback `transferFrom`s the payer straight to the book, and the book requires its balance of the token to grow by
  exactly what it asked (`FeeOnTransfer` otherwise): a token that charges on transfer is refused as an input. The
  callback answers only the book and only while a swap runs (`BadCallback`), so the payer's allowance to the router
  moves the payer's tokens only into the book, only for a take of a swap the payer called (one token: a swap's take's
  input, a route's FROM_PAYER hops' one).
- The output is the amount the book sent, not measured at the recipient (Uniswap's V3 and V4 routers take their pools'
  amounts the same way): a token that charges a fee only on the book's transfer out (one switched on after listing, say)
  delivers that much less than `received`, and amountOut bounds the amount sent. Such a token is the SDK's to leave off
  its allowlist, as with any token whose transfers misbehave.
- Token calls accept a return of nothing or a word 1 (true), and a token with no code fails.
- It rests on the core: the book pulls only from its caller, and with CALLBACK asks its caller alone. Whenever the
  core's pin moves, check that it still does.

## Native ETH

With `weth != 0`: `msg.value > 0` requires amountIn == msg.value; the payer is then the router itself, whose callback
pays WETH only (`BadCallback` for another token), wrapping exactly what the book asks (`WETH.deposit`), so what the
takes do not take stays ETH and goes back to msg.sender at the end. UNWRAP_OUT (the output WETH) has the book pay the
router, which unwraps the book's amount and sends it to the recipient. The output is WETH when its token's registry id,
read from the take's C (a buy's base, a sell's quote; a route's delivered token), is WETH's, which the router keeps from
its construction (`WethNotListed` before a market of WETH is listed). A take whose output is another token delivers a
nonzero amount only as `BadUnwrap`, rather than leave that output in the router, whatever amountOut is (takes that
delivered nothing pass, and amountOut decides). The book is the router's immutable counterparty, whose amounts the
router takes as delivered on every path, and WETH moves no fee: the router unwraps exactly what the swap's takes paid
it, so WETH sent to it by mistake is never delivered (it stays for a sweep), and no WETH balance is read. Otherwise
msg.value must be 0. `receive()` accepts ETH only from WETH, cheap enough for WETH9's 2,300-gas `transfer`.

## Permit

`swapWithPermit` and `swapRouteWithPermit` call `permit(msg.sender, router, value, deadline, v, r, s)` on
`permit.token` and ignore the result, then require `allowance(msg.sender, router) >= amountIn` on that token whatever
the permit did: a
permit front-run from the mempool (it fails here, the allowance is there), WETH9 (no permit, a payable fallback: the
call does nothing) and DAI (another permit: it fails) all end at that check. They are not payable. No Permit2.

## Safety

- The payer pays only what the takes paid, of one token, at most amountIn: the callback is the only pull, and it
  answers the book alone, inside a swap; a route's FROM_PAYER hops are checked to pay one token, and the router checks
  the total against amountIn.
- A hop from the router's account is checked against what earlier hops of the route put there (`HopOverspent`): no
  route spends what other routes kept or what was sent to the router.
- What a swap delivered is the takes' amounts as the book returns them (the book is the router's immutable counterparty,
  whose charge it already takes the same way), native ETH out included: a WETH output by its registry id, the book's
  amount unwrapped.
- One transient lock, the payer's slot itself: a token hook or an ETH recipient re-entering a swap reverts `Locked`,
  and so does a sweep while a swap runs.
- A crafted C (an attacker's market, equal ids, an id with no token) moves only the sender's own tokens, within the
  swap's bounds: the book refuses it, or pays and delivers what its own accounting says. Listings are permissionless
  (OLO_INDEXING 6), so the route and its token allowlist are the SDK's.
- `keep` only bounds what a route keeps of its own intermediate leftovers; amountIn and amountOut bound the price. A
  keep is signed inside the packed `hops`, which a wallet shows only as bytes, so the sender relies on the SDK to set
  each to the rounding dust it computed: a larger keep leaves the protocol the price improvement and pad that would have
  come back to the sender, still within amountIn and amountOut.
- On a proprietary market the book asks the market's policy about its caller (`NotAdmitted`, OLO_INDEXING 3), and the
  router is that caller for every swap: it has no owner, and anyone may call it. A policy that admits the router admits
  everyone who swaps through it, whatever the policy says of them directly. A market for its members alone leaves the
  router out: its members take through their own Broker clone (BROKER_HOSTING.md, Proprietary markets) or call the book
  themselves. A policy may admit the router on purpose (a market that restricts its makers only, say): taking through
  the router is then open to all.
- Tests (`test/OloRouter.t.sol`): exact in and exact out in base and quote mode, the auto amount, fill-or-kill, this
  page's recipes to the wei, the packed words, validation and the take words refused, a fee switched on after listing
  (the book's amount reported), re-entry (`Locked`), permits (front-run, short), versions (an older version fills at
  its own fee; another version fills nothing), native ETH in (WETH only) and out (`swap` and `swapRoute`; stray WETH
  never delivered), routes (two hops kept or refunded, the router's balance never spent, splits, a hop skipped, split
  then merge, the last hop's rule, a truncated hop, one token paid, one token delivered, a route of one token), the
  sweep (anyone's, to the fee recipient; no owner), and fuzzing of swaps and two-hop routes; every swap checked
  against the balances (the payer paid what the router charged, the recipient got what it says, the router's wallets
  and ETH did not move, its book account grew by at most the signed keep, and it logged nothing).

## What it does not do

- No flip of its own choosing: a FLIPS hop runs the flips its sender's calldata names, and nothing else; no flip outside
  a FLIPS hop.
- No takeThenRest: a rest would be the router's order (its escrow, only the router could cancel it). A user who wants
  the unfilled part to rest calls the book's `takeThenRest` directly.
- No on-chain quote, no list filtering (dead, moved or replaced orders are the book's to skip), no probing (a take's
  modes are QUOTE and FOK), no fee-on-transfer tokens, no measure of the recipient's balance, no Permit2, no pause, no
  upgrade, no swap event of its own.

## Gas

Frame gas from `vm.lastFrameGas` (`test/GasBenchRouter.t.sol`; with `--isolate` it includes the transaction's intrinsic
gas) and receipt gas (the frame less its refund, capped at a fifth). Warm book and router: past swaps left dust in the
router's accounts (written words, as in a running market), the direct taker took once, both approved for good, the
recipient holds ETH. N orders of 2e12 base wei (q 4), a maker each, one tick apart from 34,334,567 (asks) or 34,334,467
(bids) on a 6/6-decimal market at 50 ppm; the direct take is a wallet-mode take of the same fills. One take goes
through `swap`; two through `swapRoute`. The book and the router are the shipping artifacts, as they ship (the tests
deploy them from there: the book from the core's build, `lib/v1-core/out-hirun/`, the router from
`out-hirun/`):

```shell
script/build.sh
forge test --isolate --match-contract GasBenchRouter -vv
```

| Row | Direct wallet take | Router, frame | Router, receipt | Over the direct take |
| --- | --- | --- | --- | --- |
| exact in, sell B (base mode), 1 order | 72,465 | 78,775 | 78,775 | +6,310 |
| exact in, spend Q (quote-mode buy), 1 order | 73,438 | 79,733 | 79,733 | +6,295 |
| exact out, buy B (base mode), 1 order | 72,560 | 78,927 | 78,927 | +6,367 |
| exact out, receive Q (quote-mode sell), 1 order | 73,240 | 79,634 | 79,634 | +6,394 |
| exact in, sell B (base mode), 5 orders | 97,152 | 103,468 | 103,468 | +6,316 |
| exact in, spend Q (quote-mode buy), 5 orders | 99,060 | 105,361 | 105,361 | +6,301 |
| exact out, buy B (base mode), 5 orders | 97,211 | 103,584 | 103,584 | +6,373 |
| exact out, receive Q (quote-mode sell), 5 orders | 98,891 | 105,291 | 105,291 | +6,400 |
| exact in, sell B (base mode), 20 orders | 189,860 | 196,200 | 196,200 | +6,340 |
| exact in, spend Q (quote-mode buy), 20 orders | 195,196 | 201,521 | 201,521 | +6,325 |
| exact out, buy B (base mode), 20 orders | 189,727 | 196,124 | 196,124 | +6,397 |
| exact out, receive Q (quote-mode sell), 20 orders | 195,214 | 201,638 | 201,638 | +6,424 |
| exact in, spend Q, one slot of 4 asks | 78,697 | 84,998 | 84,998 | +6,301 |
| exact in, spend Q, 5 slots of 4 asks | 125,848 | 132,179 | 132,179 | +6,331 |
| ETH in, exact in (sell WETH), the unused ETH sent back | 72,737 (WETH) | 110,262 | 90,362 | +17,625 |
| ETH in, msg.value exactly what the take sells | 72,737 (WETH) | 103,257 | 83,357 | +10,620 |
| ETH out, exact out (buy WETH, unwrapped) | 72,922 (WETH) | 115,561 | 95,661 | +22,739 |
| two hops exact in, B -> Q -> C | 145,843 (two takes, two transactions) | 104,589 | 104,589 | -41,254 |
| the same two hops against a contract wallet's two takes | 116,574 (two takes, one transaction) | 104,589 | 104,589 | -11,985 |
| two takes on one market, version 1 then version 2, exact in sell B | 144,858 (two takes, two transactions) | 104,611 | 104,611 | -40,247 |
| two takes on two markets of one pair (50 then 100 ppm), exact in sell B | 144,858 (two takes, two transactions) | 104,611 | 104,611 | -40,247 |

A direct take earns no refund (its receipt is its frame). The router's swap of one take costs 6,310 over the wallet's
own take of the same fills: the book's address cold to it, 2,600 (a wallet's call has it warm as the transaction's
target); its own frame, about 1,700; the book's `takeAndPay` over its `take`, about 880 (the entry's dispatch, the lock,
the callback's settle); the callback and its `transferFrom` over the book's own pull, about 760; and 364 of call data
(228 bytes, the take 164). The input and the output move by the same two transfers as the wallet's own take. The same
take through `swapRoute` costs 1,602 more (its packed hop and route bookkeeping; reading FLIPS in every hop is 96 of it,
below). Splits are cheaper through the router than as separate transactions: two takes of one pair share one
transaction. Split then merge (B -> Q on two versions of M into the router's account, then Q -> C) costs 127,485 receipt
(`router_split_merge`). The permit entries (a permit token's market, a sell of one order signed for exactly the take)
cost 93,630 (`router_permit`) and 95,099 as a one-hop route (`route1_permit`), the signer having made one permit swap
before. A swap to its sender may name it or leave the recipient 0, which the router reads as the sender: from an address
with no zero byte, as a wallet's, 78,979 and 78,742 (`router_sell_base_1_to_self_named`, `_zero`), 20 nonzero bytes of
call data less, 237.

Two takes have two direct baselines, and a routing design should be held against both. The direct rows above are two
transactions, each paying the 21,000 base and its own cold accesses: the router saves about 41,000 against them. A
contract wallet that has approved the book sends the same two takes in one transaction, the second sized by the first's
output and paying C to the recipient with `takeAndPay` (`TwoTakeWallet` in the gas test, with no signature or owner
check of its own; row `wallet_two_hops`): 116,574 against the router's 104,589, so the router still saves 11,985
(10.3%), its intermediate Q staying in its book account where the wallet's leaves and comes back by two transfers. On a
fresh router the order turns: the router's first two-hop route writes its own account of Q (17,100), which the wallet,
already holding Q, does not, and costs 138,789 against the wallet's 133,674 (`first_wallet_two_hops`).

A token's first swap costs more where its accounts and balances are first written: `GasBenchRouterFirst` runs every row
above on a fresh router (rows `first_<row>`): an exact in sell of one order pays 95,875 (receipt), the direct take
72,465, the difference being mostly the recipient's first balance of the token (17,100), which the direct taker
already held.

A FLIPS hop adds its flips to the hop (`GasBenchRouterFlips` in `test/OloRouterFlips.t.sol`, run with the other gas
tests; a pair's ask of 1e12 base wei filled, then a one-hop route selling 1e12 into its bid leg after the flip, against
the same sell into a bid leg already resting; the recipient already holds the quote and the clone's book account some
of both tokens, so no row pays a balance's first write):

| Row | Frame = receipt | Over the resting bid |
| --- | --- | --- |
| sell into a resting bid leg (no flip; `route_sell_resting_bid`) | 80,236 | |
| flip into the resting bid leg, then sell into it (`route_flip_into_live_bid_then_sell`) | 144,014 | +63,778 |
| flip into the empty bid leg, then sell into it (`route_flip_into_empty_bid_then_sell`) | 178,050 | +97,814 |
| flip a pair of an older version into the hop's, then sell into its bid leg (`route_flip_older_version_pair_then_sell`) | 222,541 | +142,305 |

The flip is the strategy's call (the hop's C checked current, the pair's version read from its tag, the pair's word and
both legs read, the claim of the filled ask and the modify that grows the resting bid, two calls to the clone; or the
claim and the place of an empty leg in one, `claimToPlace`; for an older version's pair, both legs cancelled there and
placed in the hop's version, four calls, and the pair's word moved), the router's patch of the entry in a memory copy of
the list, and the take's call to the book made in Solidity (a FLIPS hop does not use the hand-encoded calls of
`_takeAndPay` and `_take`: a hand-encoded take measured 331 less a FLIPS hop, against a flip's tens of thousands). The
strategy's record of which pair rested each leg (BROKER_HOSTING.md, "Re-create") adds a storage read per leg it reads
(about 2,100, one when the legs share a word of the record: positions side by side) and a write where a leg first rests
in a position: the empty leg here rests for the first time, in a never-written position and a never-written word of the
record (a warmed or reused position costs about 17,100 less, and a word of the record already written, the other leg's
beside it, about 17,100 less again; a leg resting again in its own position, the steady state, the record adds about
3,100), as do the moved pair's two legs. A pair moves once per version change, at its first flip after
it. A client prices a pending flip into a take as this per-pair gas.

## Build and deploy

`script/build.sh` runs this repo's `FOUNDRY_PROFILE=hirun forge build src/router/OloRouter.sol`, which writes
`out-hirun/OloRouter.sol/OloRouter.json` (ABI: its `abi`, or `out-hirun/IOloRouter.sol/IOloRouter.json`), and the core's
own builds of the book and its extension in `lib/v1-core/out-hirun/` and of the sentinel in
`lib/v1-core/out-sentinel/`; deploy the router with `(book, weth)` from any account, after a market of WETH is
listed (`WethNotListed` before: the router keeps WETH's registry id): it has no owner, so there is nothing to hand over
(the deploy script in `script/` takes it as `ROUTER=1` or `ROUTER_ARTIFACT`, with `WETH`). The tests deploy the router
from that artifact (`test/RouterBase.sol`), as they deploy the book from the core's, and stop if it is missing or a
source it was built from has changed since (`script/olo/Artifacts.sol`'s stale-artifact check, which the deploy script
and the devnet run too): rebuild after changing the router.

The router lives outside the core's tree, so its build never touches the book's bytecode. Its size and hash are the
README's table ("The shipping builds"), which `python3 script/check-artifacts.py` prints.

Under via-IR a contract's bytecode can depend on every source in the compilation unit, so the production build
compiles `src` only and tests and scripts never change it; recheck the router's hash after changing any file under
`src` or the core files it imports.

## How an SDK builds a swap

- **A version**: each version's C: `MarketListed`'s config for version 1, the `MarketConfigSet` that made a later one,
  `configOf(marketId)` for the current (C's top 4 bytes the id, bits 208-223 the version); the pair on the token
  allowlist (listings are permissionless).
- **A take**: c the C of the version whose orders the list names, with the take list built as OLO_INDEXING 6 says
  (resting orders of that version on the consumed side, best price first, pool entries and batch groups at the tick
  seen; the caller's own orders left out), then absorbers (orders of that version of a smaller q than the one the
  request stops in, best price first within each q, kept only if they lower the residual), then backups of that version
  in case the front ones move. Orders of another version of the market go in a take of their own, as a split. Each
  entry's tick is the taker's bound there (an order fills at its own tick while that is the entry's or better).
- **One take or a route**: one take is `swap`; anything else is `swapRoute`, its first hop (or every hop of a split)
  FROM_PAYER, its last (or every hop of a split) TO_RECIPIENT, an intermediate hop's `keep` its expected leftover.
- **Flip to Make pairs**: a pair of a Broker clone whose FlipStrategy is enabled and seated has, once a leg filled, a
  flip pending into its other leg: a filled bid's base, all of it, added to the ask leg; a filled ask's quote proceeds,
  all of them, added to the bid leg as the largest bid they escrow at its tick; in the market's current version, the
  leg rested again at its position when it is empty (BROKER_HOSTING.md, FlipStrategy). A take that wants it names the
  leg in its list as an ordinary pool entry, at the leg's tick and position, and its hop carries FLIPS and the flip (the
  strategy, the pair's id in the position field, the probes, that entry's offset); a swap with flips is a one-hop route,
  and its C is the market's current version. The flip's gas is the taker's: price it into the take as a per-pair gas
  cost (a flip into a leg that rests costs less than one that rests an empty leg in a never-written position). Direct
  takes on the book cannot flip, so they see only what the legs hold now.
- **Recipes** (a 6/6-decimal market at 50 ppm; an ask and a bid of 5e12, q 4, at P 2.34567 and 2.34467; checked to the
  wei by `test_recipes`):

| Case | amountIn / amountOut | Take | Result |
| --- | --- | --- | --- |
| exact in, sell 1,111,000 B | 1,111,000 / min | sell, base mode, E = 1,110,000, FOK maxLeft 0 | charged 1,110,000 B; 2,602,452 Q received |
| exact out, buy exactly 1,111,000 B | max 2,700,000 / 1,111,000 | buy, base mode, B' = 1,120,000, FOK maxLeft 9,000 | charged 2,627,283 Q; 1,120,000 B received |
| exact in, spend 1,111,000 Q | 1,111,000 / min | buy, quote mode, 1,111,000, FOK maxLeft 23,458 (the ask's stop bound) | charged 1,102,521 Q (the paid fixed point); 470,000 B received |
| exact out, receive 1,111,000 Q | max 500,000 / 1,111,000 | sell, quote mode, 1,134,447 (it sells as A' = 1,125,386 does), FOK maxLeft 23,447 (the bid's stop bound) | charged 480,000 B; 1,125,384 Q received |

- **Exact in**: the first take is input-sized and explicit with the quote's executable amount and tolerance: a
  base-mode sell E with maxLeft 0 (or a slack); a quote-mode buy A with maxLeft max(A - paid, the list's stop bound)
  (OLO_INDEXING 3: a listed ask taken in part, repriced or replaced by a backup leaves at most that while a listed
  order has units, so the take reverts only when the listed orders run out). Later hops are auto with maxLeft = max(the
  expected left, the hop's stop bound), and the hop before signs that as its keep. amountOut is the expected output less
  the slippage allowed.
- **Exact out**: sized backwards, each take output-sized for what the next needs: a base-mode buy of B' (the smallest
  executable amount >= B), FOK maxLeft B' - B; or a quote-mode sell whose budget is the largest, up to the need plus
  the list's stop bound, that sells as A' (the smallest budget receiving the need) does, maxLeft that budget less the
  need. An intermediate hop may be padded by the slippage allowed; its keep is the unpadded request's rounding dust, so
  the pad and any price improvement come back to the sender. amountIn is the expected input plus the slippage allowed.
- **FOK's 77 bits**: maxLeft is params bits 121-197; a tolerance past 2^77 - 1 (orders of q 24 and up) is sent as
  2^77 - 1 while the quoted book's left fits; past that the take goes without FOK, the swap's own amountOut and
  amountIn bounding it.
- **Never** an explicit take of amount 0 (it is auto), WALLET or another mode bit, params carrying a tag (bits
  206-255), a route whose last hop lacks TO_RECIPIENT, a route whose FROM_PAYER hops pay two tokens or whose
  TO_RECIPIENT hops deliver two, a token that charges a fee on transfer (the router reports what the book sent); a
  request with nothing executable is refused before it is sent.
- **Replay the router** to quote: each take's amount (auto from its source) walked over the indexed book as the book
  walks it (OLO_INDEXING 3), the route's holdings and keep as above. On an unchanged book the quote is the execution.
- **Calldata**: `swap(c, take, amounts, dest, list)` or `swapRoute(amounts, dest, hops)` (Interface: amountIn and
  amountOut in `amounts`; the recipient (0 for the sender), the deadline a few blocks out and UNWRAP_OUT in `dest`; each
  hop packed as C | take | keep (uint112) | the list's length (uint16) | the list). ETH input as msg.value == amountIn
  on a take whose input is WETH, ETH output with UNWRAP_OUT on a take whose output is WETH. Approve the router once (or
  sign a permit for the permit entries, naming the token in `Permit`). Estimate gas on the final calldata and add at
  least 20%.
- **Swap or direct**: a single ERC-20 take to a wallet can also go to the book itself (`take` with WALLET when the
  sender receives, `takeAndPay` with WALLET for another recipient: 72,465 and 73,703 for the first row above), on an
  approval of the book, without a deadline or amountOut (the entries' ticks and FOK bound it), native ETH or a permit.
- **Receipts**: the return values (charged, received); on chain, the book's `Take` events (the router the taker, each
  take's fills and market key), the payer's `Transfer` to the book, the book's `Transfer` to the recipient, and the
  book's `Withdraw` logs of the router to the sender (a route's leftovers given back).
