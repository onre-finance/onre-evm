# Offer, pricing, and quoting architecture

Status: Implemented for fresh Diamond deployments.

This is the EVM form of the Solana account model. A `bytes32` deterministic ID
replaces a PDA address, operational vault balances remain in Diamond custody,
and facets are thin adapters over namespaced Diamond storage.

Every application facet declares its own external ABI. Gemforge generates the
aggregate client interface, `src/generated/IDiamondProxy.sol`, from those facet
sources, and derives deployment and upgrade cuts from the same ABIs.

The implemented scope intentionally contains:

- one pricing denomination: `Usd`;
- three access modes, `Permissioned`, `Permissionless` and `Whitelisted`, and two
  execution modes, `Instant` and `Worker`, chosen per offer (`Whitelisted` offers are
  `Instant` only);
- the stateless quoter kind `Nav` (with its deprecated alias `NavPermissionless`), plus the stateful
  proprietary automated market maker kind, `PropAmm` (Prop AMM);
- per-token Buffer state, accrual, settlement, and managed-token supply-change
  callbacks;
- no separate redemption-offer configuration.

All five configuration types use `enabled`: managed tokens, pricers, quoters, fee
configs, and offer configs. Creation explicitly sets it to `true`; `false` blocks
execution while preserving configuration reads. The S4 flag-polarity change
requires a fresh Diamond deployment; existing stored flags are not migrated.

## Domain graph

```mermaid
---
config:
  flowchart:
    curve: stepAfter
---
flowchart TB
    subgraph Control["Global control and reporting"]
        AppConfig["<b>Application configuration</b><br/>kill switch<br/>approvers<br/>permissionless settlement account"]
        TokenConfig["<b>ManagedTokenConfig</b><br/>enabled<br/>decimals"]
        MarketStats["<b>MarketStats</b><br/>derived view - not stored<br/>APY<br/>circulating supply<br/>USD NAV<br/>NAV adjustment<br/>TVL"]
        Roles["<b>Application roles</b><br/>DEFAULT_ADMIN_ROLE - exactly one boss, two-step transfer<br/>ADMIN_ROLE - emergency activation only<br/>WORKER_ROLE - fulfill or cancel requests<br/>UPGRADER_ROLE - Diamond cuts, may also be the boss"]
        DiamondCut["<b>Diamond upgrades</b><br/>add, replace, or remove selectors"]
    end

    subgraph Pricing["Deterministic USD pricing and quoting"]
        Pricer["<b>USD Pricer</b><br/>ID = hash(managedToken, Usd[, instanceId])<br/>instance 0 is canonical<br/>enabled"]
        PricingVector["<b>PricingVector</b><br/>startTime<br/>baseTime<br/>basePrice<br/>APR<br/>priceFixDuration"]
        Nav["<b>Nav Quoter</b><br/>instance ID<br/>any access and execution<br/>enabled"]
        NavPermissionless["<b>NavPermissionless Quoter</b><br/>instance ID<br/>deprecated alias of Nav<br/>enabled"]
        PropAmm["<b>Prop AMM</b><br/>instance ID and bound pair<br/>curve and cadence configuration<br/>rolling buy/sell pressure<br/>any access and execution<br/>enabled"]
    end

    subgraph Configuration["Reusable offer configuration"]
        FeeConfig["<b>FeeConfig</b><br/>instance ID<br/>basis points<br/>minimum input-token fee<br/>feeVaultId<br/>enabled<br/>tokenDecimals (0 = unbound)"]
        OfferConfig["<b>OfferConfig</b><br/>ID = hash(tokenIn, tokenOut, instanceId)<br/>tokenIn and tokenOut<br/>access, execution and derived direction<br/>quoterId and feeConfigId<br/>proceedsVaultId<br/>optional sourceVaultId, destinationVaultId<br/>haircutVaultId (Prop AMM sells without a destination)<br/>enabled"]
        Whitelist["<b>Offer whitelist</b><br/>Whitelisted offers only<br/>offerConfigId -> account -> listed"]
    end

    subgraph Custody["Diamond custody and logical vault accounting"]
        ManagedToken["<b>Managed token</b><br/>Diamond has mint and burn authority<br/>no pre-minted inventory"]
        FeeVault["<b>Fee vault</b><br/>ConfigurableVault kind = Fee<br/>per-token logical balance"]
        ProceedsVault["<b>Proceeds vault</b><br/>ConfigurableVault kind = Proceeds<br/>per-token logical balance"]
        LiquidityVault["<b>Liquidity vault</b><br/>ConfigurableVault kind = Liquidity<br/>refill target, refill share<br/>hard-wall target<br/>per-token logical balance"]
        HaircutVault["<b>Haircut vault</b><br/>ConfigurableVault kind = Haircut<br/>retained Prop AMM haircut<br/>admin-only withdrawal"]
    end

    subgraph Runtime["Runtime execution"]
        TakeOffer["<b>takeOffer</b><br/>loads access and execution from OfferConfig<br/>Permissioned: approval required<br/>Permissionless: approval empty<br/>Whitelisted: caller on the offer's whitelist, approval empty<br/>Worker execution: direct execution rejected<br/>minimum output and deadline enforced"]
        SettlementAccount["<b>Permissionless settlement account</b><br/>boss configured<br/>max token allowances to Diamond<br/>transient hop with zero retained inventory"]
        Request["<b>FulfillmentRequest</b><br/>ID = offer + user + request ID<br/>escrowed gross input<br/>partially filled by worker"]
        Fulfill["<b>fulfillWorkerRequest</b><br/>WORKER_ROLE required<br/>current USD price and fee<br/>partial or complete fill"]
    end

    Pricer -->|"embeds up to 10"| PricingVector
    TokenConfig -.->|"derives canonical USD Pricer ID"| Pricer
    MarketStats -.->|"derives the same canonical USD Pricer ID"| Pricer
    MarketStats -.->|"token identity and explicit supply exclusions"| TokenConfig

    OfferConfig -.->|"pricerId, or canonical USD Pricer when zero"| Pricer
    OfferConfig -->|"quoterId"| Nav
    OfferConfig -->|"quoterId"| NavPermissionless
    OfferConfig -->|"quoterId"| PropAmm
    OfferConfig -->|"feeConfigId"| FeeConfig
    OfferConfig -->|"proceedsVaultId"| ProceedsVault
    OfferConfig -->|"sourceVaultId, destinationVaultId"| LiquidityVault
    OfferConfig -->|"haircutVaultId"| HaircutVault
    FeeConfig -->|"feeVaultId"| FeeVault
    Whitelist -->|"offerConfigId"| OfferConfig
    Whitelist -.->|"caller must be listed"| TakeOffer

    TakeOffer -->|"loads instant-execution configuration"| OfferConfig
    AppConfig -.->|"kill switch and approval"| TakeOffer
    AppConfig -.->|"configures"| SettlementAccount
    SettlementAccount <-->|"permissionless input and output hop"| TakeOffer
    TokenConfig -->|"registered token"| ManagedToken
    ManagedToken -.->|"mint output without a source, burn input (its paid share for a Prop AMM sell) without a destination"| TakeOffer
    Request -->|"execution = Worker; either direction"| OfferConfig
    Fulfill -->|"settles escrowed input"| Request

    Roles -.->|"DEFAULT_ADMIN_ROLE"| Pricer
    Roles -.->|"DEFAULT_ADMIN_ROLE"| Nav
    Roles -.->|"DEFAULT_ADMIN_ROLE"| NavPermissionless
    Roles -.->|"DEFAULT_ADMIN_ROLE"| PropAmm
    Roles -.->|"DEFAULT_ADMIN_ROLE"| FeeConfig
    Roles -.->|"DEFAULT_ADMIN_ROLE"| OfferConfig
    Roles -.->|"DEFAULT_ADMIN_ROLE"| Whitelist
    Roles -.->|"DEFAULT_ADMIN_ROLE"| TokenConfig
    Roles -.->|"DEFAULT_ADMIN_ROLE"| FeeVault
    Roles -.->|"DEFAULT_ADMIN_ROLE"| ProceedsVault
    Roles -.->|"DEFAULT_ADMIN_ROLE"| LiquidityVault
    Roles -.->|"DEFAULT_ADMIN_ROLE: enable or disable"| AppConfig
    Roles -.->|"ADMIN_ROLE: enable only"| AppConfig
    Roles -.->|"WORKER_ROLE"| Fulfill
    Roles -.->|"UPGRADER_ROLE"| DiamondCut
```

## Deterministic identities

The EVM IDs mirror the proposed PDA seed boundaries:

```text
USD Pricer         = hash("onre.pricer", managedToken, Usd)              instance 0 (canonical)
                     hash("onre.pricer", managedToken, Usd, instanceId)  other instances
Quoter             = hash("onre.quoter", kind, instanceId)
FeeConfig          = hash("onre.fee_config", instanceId)
ConfigurableVault  = hash("onre.configurable_vault", kind, instanceId)
OfferConfig        = hash("onre.offer_config", tokenIn, tokenOut, instanceId)
FulfillmentRequest = hash("onre.fulfillment_request", offerConfigId, user, requestId)
```

For Quoters, `kind` selects the behavior family and `instanceId` selects one
independently configurable instance within that family. Multiple `Nav` or
`PropAmm` instances can therefore coexist. `NavPermissionless` prices exactly like
`Nav` and is deprecated; it stays in the enum because its ordinal is stored in
existing quoters and hashed into their IDs.
Kind-specific settings are stored under the resulting `quoterId`; mutable
settings are not included in the identity hash.

Every kind is first created through `createQuoter(kind, instanceId)`. Quoter
kinds with additional state then expose a typed configuration function. For
`PropAmm`, `configurePropAmm` binds the pair on its first call and updates
only the mutable curve, cadence, and wall settings on later calls. The cadence
start shift is separate: `setPropAmmCadenceU0Max` sets it on a configured instance
(see "Cadence start shift" below). An unconfigured `PropAmm` cannot be assigned to
an OfferConfig.

A `PropAmm` proprietary automated market maker instance is immutably bound to one
asset and one managed token.
Multiple instances may use the same pair while keeping independent curve
configuration and rolling pressure. The asset-to-managed and managed-to-asset
`OfferConfig`s may reference the same instance; its curve then prices both, and
each direction's volume relieves the pressure the other has accumulated (see
"Prop AMM pricing" below).

A NAV-quoted offer can also feed an instance without being priced by it. The boss
links it with `setOfferPressureQuoter(offerConfigId, pressureQuoterId)`; zero
detaches. The offer still trades at NAV, and each execution records its volume
in the linked instance as a curve-priced trade of its direction would: the net
input for a buy, the NAV output for a sell, and one trade toward that direction's
cadence count. The
link must be a Prop AMM quoter bound to the offer's pair. An offer quoted by a
Prop AMM always records into that quoter, so it can only name that same quoter,
and a linked NAV offer must be detached before it is switched to a different
Prop AMM quoter. Linking and detaching never reset accumulated pressure.

The link is independent of the offer's own quoter once set. A Prop AMM-quoted
offer that explicitly names its quoter keeps that link when it is switched to a
NAV quoter, and goes on feeding the instance at NAV; one that left the link at
zero stops recording. Disabling the linked quoter stops offers priced by it, but
a linked NAV offer keeps recording into it, so its pressure is current if it is
re-enabled. Detach to stop recording.

`getOfferConfig` returns the link as `pressureQuoterId`, the fifteenth word of
the stored `OfferConfig`.

An `OfferConfig` is identified by its directed pair and a boss-chosen
`instanceId`, so a pair can hold any number of offers, for example two
permissionless offers with different fees. Access and execution are stored
properties of the offer, not part of its identity. A reverse route is a
different directed pair.

Offers created before instance IDs hashed their flow in the position that now
holds the instance ID. Both encode as one word, so those offers keep their ID as
the instance equal to their old flow ordinal: `Permissioned` is instance 0,
`Permissionless` instance 1, and `Worker` instance 2. New offers on such a pair
must use another instance ID. Their access byte also held the flow: `0` and `1`
mean the same access today, but a legacy Worker offer's `2` reads as `Whitelisted`
until `migrateOfferConfigs` rewrites it (see `DEPLOYMENT.md`).

Direction is derived from which token is a registered managed token:

```text
tokenOut is a registered managed token -> AssetToManaged
tokenIn  is a registered managed token -> ManagedToAsset
both or neither                         -> reject
```

`tokenIn`, `tokenOut`, `instanceId`, `access`, `execution`, and `direction` are
immutable. The referenced
Quoter, FeeConfig, and vaults can be replaced by governance while preserving
the route identity.

## Source and destination custody

Each offer names up to two Liquidity vaults, as on Solana:

- `sourceVaultId`, output custody: the output is paid from this vault's balance
  of `tokenOut`. Required for a sell. Optional for a buy: without one the
  managed output is minted; with one it is paid from the vault's managed-token
  inventory, and a shortfall reverts with `InsufficientLiquidityError` instead
  of minting.
- `destinationVaultId`, input custody, optional: a buy routes its refill share of
  the net input here, up to the vault's target, and the rest to proceeds. A sell
  accounts its whole net managed input here instead of burning it.

Both must be `Liquidity` vaults. One vault may hold both roles, because balances
are kept per token. Both are set at creation through `MakeOfferConfigParams`, and
afterwards by the boss with
`updateOfferConfigReferences(offerConfigId, quoterId, feeConfigId, proceedsVaultId, sourceVaultId, destinationVaultId, haircutVaultId)`,
which replaces all six references under the creation rules, zero clearing a
vault. It reverts with `NoChangeError` only when none of the six changes.
`OfferConfigCreated` and `OfferConfigReferencesUpdated` carry the vaults, with
`sourceVaultId`, `destinationVaultId` and `haircutVaultId` as their last three
fields, and each successful update emits `OfferConfigReferencesUpdated` once.
`getOfferConfig` returns the destination as its seventeenth word and the Haircut
vault as its eighteenth.

`sourceVaultId` occupies the slot of the former single `liquidityVaultId` and
`destinationVaultId` is appended, so deployed offers keep their behaviour without
a migration: a sell's liquidity vault is its source, and a buy without one still
mints. A deployed buy that named a liquidity vault for refills would read it as
its source; none exists on Ethereum mainnet, and the upgrade rehearsal asserts it.
Such an offer must have its references re-set with the upgrade; see
`DEPLOYMENT.md`.

A buy's source vault is stocked with the managed token by anyone through
`depositConfigurableVault(vaultId, managedToken, amount)` after approving the
Diamond; `DepositLiquidityVault.s.sol` deposits asset tokens only and refuses a
buy without a destination. `previewExecution` of such a buy reverts with
`InsufficientLiquidityError` when the source cannot pay the quote; the debit
checks again at settlement.

A fill that only moves managed tokens (a buy paid from inventory, a sell kept in
its destination) settles BUFFER at the point the mint or burn would have, as
Solana accrues on every trade. It accrues the same amount as a minting or burning
fill over the same time, and does nothing while the Diamond is not the token's
Buffer controller.

Managed tokens held in a source or destination vault sit in the Diamond and count
as circulating supply and TVL under the default policy: the Diamond cannot be an
excluded-supply address without also excluding the BUFFER reserve. That supply
feeds the refill targets and the Prop AMM hard-wall targets.

A Prop AMM-quoted buy needs a destination, as on Solana: its curve prices against
the destination's balance of the asset (see "Prop AMM pricing"). Creating one
without a destination, giving it a Prop AMM quoter without one, or clearing its
destination reverts with `LiquidityVaultRequiredError(offerConfigId)`. A source
does not replace it. NAV buys, linked to a Prop AMM tracker or not, need none.

A Prop AMM buy stored before buys were priced on the curve may have no
destination. It keeps trading as it did: at NAV, recording its net input as buy
volume, which relieves sell pressure as before. It also counts toward the new buy
cadence count, exactly as a NAV buy linked to the instance does; that count only
affects curve-priced buys. Execution never requires the destination; only creation
and reference updates do, so the first `updateOfferConfigReferences` on such an
offer must name a destination even when it changes another reference. That call
moves it onto the curve. A Prop AMM buy stored with a destination is priced on the
curve from the cut on. Mainnet has neither kind; the upgrade rehearsal rejects a
live one with a destination and logs any live one without.

## Haircut vault: burning only the paid share

A Prop AMM sell pays less than the NAV value of its input: the curve and cadence
haircut withholds part of it. Without a destination, such a sell burns only the
share of its net managed input `N` that it paid for, and keeps the rest as
protocol revenue in the offer's Haircut vault. With the NAV output `R` (before the
haircut, at the trade's price) and the paid output `P`:

```text
burned   = ceil(N × P / R)
retained = N − burned        -> haircutVaultId
```

Rounding up never burns less than was paid for. Example: 100 tokens at $1 with a
50% haircut pay $50, burn 50 tokens and keep 50; 100e9 + 7 base units paid at
the same rate burn 50e9 + 4 and keep 50e9 + 3. The input fee is charged first, in
the managed token, into the Fee vault; the split applies to the net input. Nothing
is retained when the payout equals the NAV output (`P == R`): a NAV sell, or a
Prop AMM sell whose effective haircut, the greater of the curve and the cadence
haircut, is zero. A zero curve haircut alone is not enough, since an active
cadence wave can still withhold part of the output.

`haircutVaultId` is set at creation through `MakeOfferConfigParams` and with
`updateOfferConfigReferences`. Exactly the Prop AMM-quoted sells without a
destination name one (`HaircutVaultRequiredError`), and it must be a vault of
kind `Haircut`; every other offer names none (`UnexpectedHaircutVaultError`): a
sell with a destination keeps its whole net input there, haircut included, and a
NAV sell or any buy withholds nothing. Moving a sell between NAV and the Prop AMM,
or adding or removing its destination, changes the Haircut vault in the same call.

A `Haircut` vault has no refill target or Liquidity settings. Only an account
with `DEFAULT_ADMIN_ROLE` withdraws it, to its configured destination. It is a
logical balance like the others: the managed tokens sit in the Diamond and the
vault credits the offer's input token. The retained amount is reported by the
`ConfigurableVaultAccrued(haircutVaultId, tokenIn, retained, newBalance)` event of
the same transaction; `OfferExecuted` keeps its fields and topic, and
`previewExecution` its return value (`amountOut` is unchanged by the split).

Retained tokens stay in supply, as on Solana: like the custody vaults' managed
tokens, they count in circulating supply and TVL under the default policy, where
the Diamond is not an excluded-supply address, and accrue BUFFER yield.
The burn of the paid share runs the token's supply callback, so BUFFER accrues
there exactly as for a sell that burns everything. The burn is never zero, since
a quote that pays nothing reverts. Prop AMM pressure records the NAV output `R`,
as before and as on Solana.

`haircutVaultId` is appended to `OfferConfig`, so an offer stored before it reads
zero. Such an offer keeps burning its whole net input after the upgrade, as it
did before: execution never requires the vault, only creation and reference
updates do. This differs from Solana, where every Prop AMM sell without a
destination must have one. Deployed Prop AMM sells get a Haircut vault from the
Safe after the cut; see `DEPLOYMENT.md`.

## Selecting a Pricer

`createPricer` creates a managed token's canonical Pricer (instance 0);
`createPricerInstance` creates further ones, each with its own vectors. An offer
trades at the canonical Pricer unless the admin selects another instance, at
creation through `MakeOfferConfigParams.pricerId` or later with
`setOfferPricer(offerConfigId, pricerId)`; zero returns to the canonical Pricer.
The Pricer must exist, be enabled, and price the offer's managed token in USD.
The same check runs on the offer's current Pricer whenever its other references
are updated. Selecting emits `OfferPricerSet(offerConfigId, previous, new)`, and
`getOfferConfig` returns the stored value as `pricerId`, its sixteenth word.
The stored `Pricer` and `getPricer` are unchanged: the instance is part of the
Pricer ID and is recorded by `PricerInstanceCreated`.

Only the offer's own quotes follow the selection. BUFFER accrual, MarketStats and
liquidity targets always use the canonical Pricer, so an offer on another
instance cannot move token-wide values. Once a managed token's BUFFER is
initialized, an offer on another instance also needs the canonical Pricer to be
enabled, because every mint and burn accrues BUFFER at the canonical price.

## Access and execution

Access decides who may trade; execution decides how the trade settles. Every
combination below is supported, in either direction, with any quoter. A
`Whitelisted` offer with `Worker` execution is rejected at creation with
`UnsupportedOfferExecutionError(offerConfigId)`: worker requests are never checked
against a whitelist, so such an offer could not be used. Solana rejects it the same way.

| Access | Execution | Entry point | Approval |
| --- | --- | --- | --- |
| `Permissioned` | `Instant` | `takeOffer` | valid approver signature for the caller |
| `Permissionless` | `Instant` | `takeOffer` | approval fields must be empty |
| `Whitelisted` | `Instant` | `takeOffer` | caller on the offer's whitelist; approval fields must be empty |
| `Permissioned` | `Worker` | `createFulfillmentRequestWithApproval` | valid approver signature for the caller, checked at creation |
| `Permissionless` | `Worker` | `createFulfillmentRequest` | none |

A `PropAmm` quoter must be bound to the offer's pair. In both directions it
applies the configured liquidity, pressure, curve, and cadence dampening after
the NAV result.

`takeOffer` loads the access, execution, direction, and Quoter from the selected
`OfferConfig`, and prices from the offer's Pricer: the selected instance, or the
canonical USD Pricer of the route's managed token. The caller does not choose an
execution path or Pricer independently of that configuration. Permissioned offers require the embedded approval message and
signature. Permissionless offers require both to be empty. Whitelisted offers require the
caller to be on the offer's whitelist and both approval fields to be empty. Offers with Worker
execution reject `takeOffer` and use the escrowed fulfillment-request path, where
the worker fills the request, possibly in parts, at the price and fee current at
each fill. An approval gates request creation only; fills and cancellation need
none.

### Whitelisted offers

A `Whitelisted` offer trades only for the accounts the boss has put on that
offer's whitelist, as on Solana. The boss (`DEFAULT_ADMIN_ROLE`, the role of every
other offer setting) manages it:

- `addToWhitelist(offerConfigId, account)` lists `account` and emits
  `OfferWhitelistEntryAdded(offerConfigId, account)`.
- `removeFromWhitelist(offerConfigId, account)` removes it and emits
  `OfferWhitelistEntryRemoved(offerConfigId, account)`.
- `isWhitelisted(offerConfigId, account)` reads an entry. It is false for any
  account of an offer that is not Whitelisted or does not exist.

Both setters revert with `OfferConfigNotFoundError` for a missing offer and with
`OfferNotWhitelistedError(offerConfigId)` for an offer of another access mode.
Like Solana, where an entry is an account that `add_to_whitelist` creates and
`remove_from_whitelist` closes, adding a listed account reverts with
`WhitelistEntryAlreadyExistsError` and removing an absent one with
`WhitelistEntryNotFoundError`. The zero address is rejected with `ZeroAddressError`,
because it can never be a caller. `addToWhitelist` also refuses an offer still in
its pre-instance-ID form with `OfferConfigMigrationRequiredError`; see the upgrade
notes in `DEPLOYMENT.md`. An entry belongs to one offer: it opens neither another
offer on the same pair nor the reverse route, and it stays in place while the
offer is disabled.

The whitelisted account is the `takeOffer` caller (`msg.sender`), the account that
pays the input and receives the output, which is also the account a permissioned
approval must name. A router contract that trades for its users is whitelisted
itself, and its entry does not open the offer to those users calling directly.
This is Solana's model, where the entry's `user` is whoever signs `take_offer`,
a wallet or a router PDA trading through CPI. A caller that is not listed gets
`NotWhitelistedError(offerConfigId, caller)`. An approval is not bound to an
offer, so it never opens a Whitelisted one, and a listed caller that sends any
approval field gets `InvalidApprovalError`. Solana ignores an approval sent to a
whitelisted offer instead of rejecting it; here it is rejected, as on a
Permissionless offer.

`previewExecution` on a Whitelisted offer answers only listed callers and reverts
with `NotWhitelistedError` for others, so an integrator quoting through `eth_call`
must send it from its listed address. Previews of other access modes stay open to
anyone. Worker requests never reach a Whitelisted offer, because it never has
Worker execution.

A Whitelisted trade settles directly with the caller, as a permissioned one does,
and pays the offer's own fee config: the same fee and output as a permissioned
offer with the same references. Solana's "charges only the base fee" means the
same: its fee does not depend on access either.

### Access in reads and events

`getOfferConfig` returns the stored `OfferConfig`, every field included:
`instanceId`, `access`, `execution`, the references, `pressureQuoterId`, and
`pricerId`. Its selector is the one the earlier twelve-word view had, but its
return layout is different; `DEPLOYMENT.md` describes the switch.

`OfferConfigCreated` and `OfferExecuted` carry the offer's `OfferAccess` as
`access` (indexed in `OfferExecuted`), in the position that held the legacy
`flow` and with the same `uint8` encoding, which leaves the `OfferExecuted` topic
unchanged. `OfferConfigCreated` changed its topic for other reasons: the custody
split appended `destinationVaultId`, and the paid-share burn `haircutVaultId`
(see `DEPLOYMENT.md`):

| Stored modes | Emitted `access` |
| --- | --- |
| `Permissioned` + any execution | `0` (`Permissioned`) |
| `Permissionless` + any execution | `1` (`Permissionless`) |
| `Whitelisted` + `Instant` | `2` (`Whitelisted`) |

In the legacy `flow` field `2` meant a worker offer; `access` never carries the
execution. `getOfferConfig` returns it, and `OfferConfigModeSet` carries
`instanceId`, `access`, and `execution` when an offer is created or migrated.

Permissioned and whitelisted execution transfers input from the user to the
Diamond and output from the Diamond or mint directly to the user. Permissionless execution instead
uses the globally configured settlement account for both token legs:

```text
input:  user -> settlement account -> Diamond
output: Diamond or mint -> settlement account -> user
```

The settlement account must pre-approve the Diamond for every supported token.
Both legs are atomic, exact-transfer checked, and leave no trade inventory in
the settlement account. Worker fulfillment settles directly from escrow and does
not use it, whatever the offer's access.

Every `takeOffer` execution also carries `minimumAmountOut` and `deadline`. Settlement
reverts before collecting input when the current quote is below the caller's
minimum or the deadline has expired.

`previewExecution(offerConfigId, grossInputAmount)` is the canonical
user-facing quote. It returns the gross input, fee, net input, price, and final
output using the same path as execution.

## Quote and settlement rules

The Pricer returns USD-denominated price `P` per managed token:

```text
asset -> managed: amountOut = normalizedNetInput / P
managed -> asset: amountOut = normalizedNetInput * P
```

Every fee is charged in the input token:

```text
percentageFee = ceil(grossInput * basisPoints / 10_000)
fee           = max(percentageFee, minimumFeeAmount)
netInput      = grossInput - fee
```

`minimumFeeAmount` is denominated in the offer input token's smallest unit.
Set it to zero when the fee configuration should have no absolute floor. Since
the floor is token-denominated, an offer must reference a fee configuration
that is appropriate for its input token.

### Binding a fee config to input-token decimals

A fee config stores `tokenDecimals`: the input-token decimals its
`minimumFeeAmount` is meant for. Zero means the config is unbound. An unbound
config serves offers of any input decimals, as before. Fee configs created
before this field existed read zero, and `createFeeConfig` always creates an
unbound config.

`setFeeConfigTokenDecimals(feeConfigId, tokenDecimals)` binds a config. Only
`DEFAULT_ADMIN_ROLE` can call it. The config must exist, and `tokenDecimals` must
be between 1 and 18. The binding is set once: a second call reverts with
`FeeConfigTokenDecimalsAlreadySetError`, even with the same value, and
`updateFeeConfig` does not change it. Because zero means unbound, a config cannot
be bound for an input token with 0 decimals.

A bound config only serves offers whose stored `tokenInDecimals` equals its
`tokenDecimals`. Otherwise the call reverts with
`FeeConfigTokenDecimalsMismatchError(feeConfigId, feeConfigTokenDecimals,
offerTokenInDecimals)`. The check runs when an offer is created, when
`updateOfferConfigReferences` sets its references, and on every execution:
`takeOffer`, `previewExecution`, both fulfillment request calls, and
`fulfillWorkerRequest`. Cancelling a worker request does not read the fee
config, so a decimals mismatch does not block cancelling it.

Offers are not indexed by fee config, so binding does not check the offers that
already use the config. An existing offer with other input decimals keeps its
reference, but every execution path reverts for it until its references point to
another fee config. Check which offers use a config before binding it.

### Prop AMM pricing

The Prop AMM configuration stored per quoter instance is:

- curve peg haircut in basis points;
- curve exponent scaled by `10_000`;
- cadence threshold and maximum cadence wave, applied to each direction's count;
- fixed volume epoch duration;
- dynamic-wall sensitivity.

The cadence start shift, `cadenceU0MaxScaled`, is stored next to that configuration,
not in it, and is zero (off) until the boss sets it. Each instance also stores, in
asset base units, the current sell and buy value, the previous net sell and net buy
value, the current sell and buy count, and the epoch start. Successful buys add their net asset input to buy value and increment
the buy count; successful sells add the raw pre-curve asset output to sell value
and increment the sell count. A NAV offer linked to the instance records the same
way. State is updated before external token calls and the entire update rolls
back if settlement fails.

Each direction's pressure is its own volume net of the other direction's: net
buys are `max(buys - sells, 0)` and net sells `max(sells - buys, 0)`, so sells
relieve buy pressure exactly as buys relieve sell pressure. Relief never touches
the other direction's cadence count, and a trade's own value always counts in
full.

Volume windows have duration `D = epochDurationSeconds` and are anchored to the
instance's initial `epochStart`. Within a window, current net volume contributes
at full weight. At its scheduled end, each direction's net becomes its
previous-window pressure and decays linearly to zero over the next D, even without
trades. Quotes project this lazily; successful buys and sells advance stored
`epochStart` by whole multiples of D, never to the late trade's timestamp. After
two or more elapsed windows, old history is discarded in both directions while the
original boundary alignment is preserved. Both cadence counts expire at the same
window boundary. These boundaries are not automatically aligned with midnight or
NAV price steps; changing the configured D applies the new duration to the stored
epoch anchor. Solana's modular Prop AMM uses the same fixed boundaries.

For example, with D=100 and net sells of 100 in the first window, the historical
contribution at elapsed times 100, 150, 199, and 200 is 100, 50, 1, and 0.
A sell of 20 at 199 therefore quotes with total pressure 21. Executing it keeps
the epoch start at 100: the old 100 disappears at 200, and the new 20 then begins
its own decay. A buy behaves the same way with net buys.

The curve is asset-denominated and the same for both directions. It prices against
the vault that holds the asset for the trade, at its balance before settlement:
a buy's destination, before the buy's refill, and a sell's source. The trade's
asset value `A` is a buy's net asset input and a sell's raw NAV asset output; the
NAV output `R` it reduces is the managed output of a buy and the asset output of a
sell. `A` is first checked against the vault's actual balance and a larger trade
reverts with `InsufficientLiquidityError`, as does any trade against an empty
vault. The vault's curve target caps the hard-wall reserve: the lower of its
refill target and its hard-wall target, ignoring one that is zero, as a share of
TVL converted into the asset's decimals. With neither set, the curve prices
against the whole balance:

```text
curveTargetBps    = lower nonzero of (refillTargetBps, hardWallTargetBps), else 0
hardWallReserve   = curveTargetBps == 0
                    ? actualLiquidity
                    : min(actualLiquidity, TVL * curveTargetBps / 10_000)
effectivePressure = decayedPreviousNet + currentNet + A       (trade's direction)
dynamicWall       = actualLiquidity / (1 + sensitivity * effectivePressure / actualLiquidity)
effectiveLiquidity = min(dynamicWall, hardWallReserve)
utilization       = A / effectiveLiquidity
cadenceWave       = maxWave * min(count / threshold, 1)     (trade's direction, current window only)
cadenceStart      = cadenceU0Max * min(count / threshold, 1) (trade's direction, current window only)
cadenceTarget     = E(cadenceStart + (1 - cadenceStart) * min(utilization, 1)) * cadenceWave / 3
                    with E(x) = 8x / (7x + 1)
haircut           = max(pegHaircut * utilization^exponent, cadenceTarget)
amountOut         = R * max(0, 1 - haircut)
```

All curve operations use integer fixed-point arithmetic, rounding down. The
fractional-power approximation and cadence vectors match the corresponding Solana
implementation, and a buy and a sell against mirrored state quote the same
factor, as Solana's tests require. A quote that rounds to zero reverts with
`InvalidAmountError`. Since the TVL is read at quote time, a buy's curve and refill
targets use the supply before its BUFFER accrual and mint, as on Solana.

#### Cadence start shift

Without a start shift, every part of a split trade starts at utilization zero of the
cadence wave and pays almost no cadence haircut. `cadenceU0MaxScaled` (Solana's
`cadence_u0_max_scaled`, "u0 max") moves the start of the wave up as the current
window's trade count of the priced direction rises, for buys and sells alike, each
with its own prior count. It is a utilization with scale 10,000, at most 10,000
(utilization 1.0), not basis points of haircut. The base curve is not shifted, so
where it is the larger term pricing is unchanged. With zero, with no prior trade of
the direction in the window, or outside the window, every quote is identical to the
unshifted one.

The shift raises the haircut of whole trades too, small ones most. For example, on a
curve with exponent 1.9, peg haircut 36.5%, cadence wave 0.2, threshold 20 and
sensitivity 2.0, against a 1,000,000 USD vault after 20 buys in the window and with
no net volume, a 50,000 USD buy at a NAV of 1 receives:

| `cadenceU0MaxScaled` | One 50,000 buy | Ten 5,000 buys | Gained by splitting |
| ---: | ---: | ---: | ---: |
| 0 | 48,941.03 | 49,864.35 | 923.31 |
| 1,000 | 48,051.96 | 48,388.41 | 336.45 |
| 2,000 | 47,597.24 | 47,758.48 | 161.24 |
| 5,000 | 47,002.31 | 47,033.58 | 31.27 |
| 10,000 | 46,666.67 | 46,666.67 | 0.00 |

The boss (`DEFAULT_ADMIN_ROLE`) sets it with
`setPropAmmCadenceU0Max(quoterId, cadenceU0MaxScaled)`, which emits
`PropAmmCadenceU0MaxSet` with the previous and new values and keeps the config, pair
and pressure. An unchanged value reverts with `NoChangeError`, an unconfigured
instance with `PropAmmConfigurationRequiredError`. `getPropAmmState` returns the
stored value as its last field. The setter (new value against the stored config) and
`configurePropAmm` (new config against the stored value) enforce the same limits as
Solana and revert with `InvalidAmountError`: a value of at most 10,000 and, unless it
is zero, a cadence wave of at most 30,000 (3.0) and a starting haircut strictly below
100% at a full count, which at wave 30,000 excludes 10,000. A wave above 30,000
therefore needs the shift set to zero first.

For `AssetToManaged`, the Diamond collects the input asset, accounts the fee in
the Fee vault, refills the destination vault (after a Prop AMM buy was priced
against its balance before the refill), accounts the remainder in
the Proceeds vault, and mints the quoted managed-token output, or pays it from
the source vault's inventory when the offer has one. For a permissionless offer
the output recipient is the settlement account, whose allowance lets the Diamond
transfer the output to the user. A minting offer needs the Diamond to hold the
managed token's mint authority.

The refill is `min(max(target - balance, 0), netInput * refillShareBps / 10_000)`,
rounded down, where `netInput` is the input after the fee and the target is the
vault's `refillTargetBps` of TVL. It is zero when either the target or the share
is zero: a share of 10,000 fills the whole deficit first, and a share of zero
disables buy refills. Vaults created before the share existed read zero. The
boss (`DEFAULT_ADMIN_ROLE`) sets the share and the hard-wall target with
`setLiquidityVaultSettings(vaultId, refillShareBps, hardWallTargetBps)`,
Liquidity vaults only, each at most 10,000. `previewExecution` reports
`liquidityRefillAmount` and `proceedsAmount` as zero; the split is computed at
settlement and reported in `OfferExecuted`.

Minted managed-token supply is circulating unless its holder is explicitly
configured as an excluded-supply address.

For `ManagedToAsset`, the Diamond pulls or has already escrowed the managed-token
input, accounts the input fee, burns the net input (or, with a destination vault,
accounts it there; a Prop AMM sell with a Haircut vault burns only the paid share
and accounts the rest there), debits the source vault, and transfers the asset
output. Permissionless execution sends that output through the settlement account
before it reaches the user.

Every token transfer used by deposits, settlement, vault withdrawal, and
request cancellation verifies both sides of the balance change. The sender
must lose exactly the requested amount and the recipient must receive exactly
that amount; taxed, rebasing, or otherwise non-exact behavior reverts the full
transaction.

Worker request creation does not lock a price or fee. Every partial fill reads
the current USD Pricer and FeeConfig, then updates `fulfilledInputAmount`.
Cancellation returns only the unfilled input.

## Diamond boundaries

- `DiamondCutFacet` requires `UPGRADER_ROLE`; the boss may also hold that role.
- `diamondCut` routing cannot be removed, so an upgrade cannot accidentally
  delete the only upgrade entry point; replacement remains available.
- `OnRePricerFacet` configures USD Pricers and embedded vectors.
- `OnReQuoterFacet` configures NAV and pair-bound Prop AMM instances.
- `OnReOfferFacet` delegates FeeConfig policy to `LibOnReFeeConfig`,
  OfferConfig lifecycle and offer whitelists to `LibOnReOfferConfig`, and runtime
  execution to `LibOnReOffer`; it also exposes the canonical gross-input execution
  preview.
- `OnReFulfillmentFacet` owns worker request creation, partial fulfillment, and
  cancellation.
- `OnReConfigurableVaultFacet` owns reusable vault instances, deposits,
  fixed-destination withdrawals, and per-token accounting.
- `OnReMarketStatsFacet` derives canonical circulating supply and TVL while
  consuming price and APR data from the token's USD Pricer.

All facets use `LibOnReStorage`; none declares ordinary mutable state.
