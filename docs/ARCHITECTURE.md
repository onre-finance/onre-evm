# EVM application architecture

The EVM application is an EIP-2535 Diamond. `OnReDiamond` is the permanent
address used by token inventory multisigs, users, and integrations. Its fallback
delegates each function selector to an installed facet.

The offer domain is documented in
[`docs/OFFER_ARCHITECTURE.md`](OFFER_ARCHITECTURE.md), including the
Mermaid graph, deterministic IDs, compatibility matrix, and settlement rules.

The diamond core lives in `src/diamond/contracts/`. That `contracts/`
subdirectory is not decoration: Gemforge resolves the diamond library it
generates against, so the layout has to match what its templates import. See
[`docs/DEPLOYMENT.md`](DEPLOYMENT.md).

## Facets

- `DiamondCutFacet` performs atomic add, replace, and remove upgrades.
- `DiamondLoupeFacet` exposes selector-to-facet discovery and ERC-165 support.
- `OnReAccessControlFacet` exposes the OpenZeppelin `IAccessControl` role API.
- `OnReConfigFacet` implements token and application administration.
- `OnRePricerFacet` implements the reusable USD Pricer and pricing vectors.
- `OnReQuoterFacet` implements reusable `Nav`, `NavPermissionless`, and
  pair-bound stateful `PropAmm` dispatch. Every quoter kind uses the same
  creation entrypoint; kind-specific state is applied through typed
  configuration functions.
- `OnReOfferFacet` implements FeeConfigs, OfferConfigs, and access- and execution-dispatched
  `takeOffer` execution.
- `OnReFulfillmentFacet` implements escrowed worker requests and partial fills.
- `OnReConfigurableVaultFacet` implements reusable Fee, Proceeds, Liquidity,
  BufferReserve, and Haircut vault instances.
- `OnReBufferFacet` implements per-token Buffer configuration, accrual, manual
  settlement, boss-authorized reserve burns for USD asset adjustments, and the
  token supply-change callback.
- `OnReViewFacet` exposes application and domain records.
- `OnReMarketStatsFacet` derives APY and NAV from the canonical USD Pricer,
  derives circulating supply from token balances, and combines them into TVL.

Facets are thin external ABI adapters. Domain behavior lives in internal
libraries so Solidity inlines reachable logic without an `address(this)`
cross-facet call.

The internal libraries follow the same responsibility boundaries:

- `LibOnRePricer` owns pricing-vector lifecycle and USD price production only.
- `LibOnReMarketStats` owns circulating supply, TVL, APY, and NAV-adjustment
  derivation. Offer settlement uses its canonical TVL calculation for
  liquidity-vault refill targets.
- `LibOnReConfig` owns managed-token and supply-exclusion configuration, while
  `LibOnReAppConfig` owns approvers and emergency control.
- `LibOnReFeeConfig` owns reusable basis-point and minimum input-token fee
  policy and fee calculation.
- `LibOnReOfferConfig` owns pair-and-instance configuration and reference
  validation.
- `LibOnRePropAmm` owns proprietary automated market maker (Prop AMM) configuration
  validation, rolling buy/sell pressure, and dynamic-wall orchestration.
- `LibOnRePropAmmMath` owns the pure fixed-point curve and cadence formulas that
  must remain numerically aligned with the Solana implementation.
- `LibOnReApproval` owns EIP-712 approval verification.
- `LibOnReOffer` owns direct and worker settlement against validated
  configuration.
- `LibOnReBuffer` owns per-token Buffer accrual, fee splitting, supply
  reconciliation, NAV-preserving reserve burns, and logical-vault accounting.
- `OnReMath` owns shared pure arithmetic; domain libraries add policy around
  those calculations rather than duplicating the formulas.

Each application facet declares its own external ABI. There is no hand-written
domain interface layer: Gemforge parses the facet sources and generates
`src/generated/IDiamondProxy.sol`, the aggregate client interface, from them.
That interface is regenerated on every `gemforge build`, so it cannot drift from
the deployed selector set.

A registered managed token can have several USD Pricers, told apart by an instance
ID. Instance 0 is the canonical Pricer: its ID is derived from the managed token
address alone, and BUFFER accrual, MarketStats and liquidity targets always read
it. An offer is priced by the canonical Pricer unless it stores another instance
of the same managed token in `pricerId`. There is no mutable main-Pricer pointer.

## Storage and upgrades

Diamond selector tables, OnRe application state, and application roles use
separate ERC-7201 namespaces. Facets must access shared state through the
corresponding storage library; they must not declare ordinary state variables.

This layout targets a fresh, not-yet-deployed Diamond and does not preserve an
earlier application storage layout.

Fresh deployment is two transactions: `DiamondProxy`'s constructor installs
`DiamondCutFacet` and `DiamondLoupeFacet`, then a single cut installs every
application facet and calls `OnReDiamondInit.init`. The runtime Diamond does not
expose a reusable initializer. Every later cut should include an initializer
when storage migration or invariant restoration is required.

The proxy constructor makes its deployer the upgrader so that first cut can be
signed; `OnReDiamondInit.init` replaces it with the configured upgrader (a no-op
if the deployer is the configured upgrader) and drops any transfer the deployer
started before it.

Diamond cuts require `UPGRADER_ROLE`; there is no separate Diamond-owner
authority. Like a Solana program's upgrade authority, the Diamond has exactly
one upgrader, stored in its own slot (`upgrader()`). Authority comes from that
slot alone: `hasRole(UPGRADER_ROLE, account)` and the `diamondCut` check answer
`account == upgrader()`, whatever the role entries say, so a pending upgrader or
a stale entry left by a migration holds nothing:

- The current upgrader starts a hand-over with `beginUpgraderTransfer(newUpgrader)`
  and may cancel it with `cancelUpgraderTransfer()`; starting a new one replaces
  (and cancels) a pending one. The new upgrader must call
  `acceptUpgraderTransfer()`. Until then it is only `pendingUpgrader()` and holds
  nothing.
- Acceptance moves the slot and, in the same transaction, the role entries,
  emitting `RoleRevoked`, `RoleGranted` and `UpgraderTransferred`. The entries are
  kept in step only so the role events read correctly; they authorize nothing.
  After a migration that left an old entry behind, `RoleGranted` can be missing
  when that account later becomes the upgrader, so indexers should follow
  `UpgraderTransferStarted`, `UpgraderTransferCancelled` and
  `UpgraderTransferred` (or read `upgrader()`) for upgrade authority.
- The boss cannot grant, revoke or override it: `grantRole`, `revokeRole` and
  `renounceRole` reject `UPGRADER_ROLE` with `UpgraderRoleManagedSeparatelyError`.
  There is no recovery by the boss and no way to remove the upgrader; a lost
  upgrader key freezes the Diamond's code. Production makes the upgrade timelock
  the upgrader, so recovery sits with that timelock's own admin.
- When the upgrader is a timelock, its `beginUpgraderTransfer`, and an
  `acceptUpgraderTransfer` by a timelock as new upgrader, are scheduled and
  executed through that timelock like any other call.

Diamonds deployed while `UPGRADER_ROLE` was an ordinary role are migrated by the
cut that installs this code; see "Upgrading a Diamond to the single upgrader" in
`DEPLOYMENT.md`. Until that migration runs the slot is zero, and only then do
the old role entries decide who may cut, exactly as before.

Application roles are:

- `DEFAULT_ADMIN_ROLE`: boss authority over role administration, token
  inventory, Pricers, Quoters, FeeConfigs, OfferConfigs, ConfigurableVaults,
  approvers, and both kill-switch activation and recovery. Exactly one account
  holds this role.
- `ADMIN_ROLE`: may only activate the kill switch. It cannot recover the
  application or perform configuration.
- `WORKER_ROLE`: partial fulfillment and worker-authorized request cancellation.
- `UPGRADER_ROLE`: may execute Diamond cuts. Exactly one account, the upgrader,
  holds this role; it may be the same account as the boss, but the boss role
  gives no power over it.

Initialization takes boss, admin, worker, and upgrader addresses; role holders
may overlap. The boss starts a transfer and the pending boss must accept it;
acceptance atomically revokes the previous boss before granting the role to the
new boss. The standard `grantRole`, `revokeRole`, and `renounceRole` functions
cannot modify `DEFAULT_ADMIN_ROLE` or `UPGRADER_ROLE`. They remain available for
`ADMIN_ROLE` and `WORKER_ROLE`. `getRoleAdmin` still reports `DEFAULT_ADMIN_ROLE`
as the admin of every role, including the two it cannot change: for
`UPGRADER_ROLE` that answer is nominal, since the boss can neither grant, revoke
nor take it over. Request owners
retain the ability to cancel their own requests.

## Read API and pricing-vector validation

Object getters reject unknown IDs or unregistered managed-token addresses with
corresponding domain errors. This includes configuration records, pricing vectors,
fulfillment requests, excluded-supply lists, and configurable-vault balances.
Pricing-vector reads check that the pricer exists before checking the vector index.
Existing disabled configurations remain readable, including while the kill switch
is active. Calculated quotes and market statistics retain their execution checks.

An existing vault with no balance returns zero; a registered token with no excluded
accounts returns an empty array. Existing Prop AMM quoters can be inspected before
configuration. Predicates such as `hasRole` and `isManagedTokenDeployed` retain their
boolean behavior, and standard ERC20 and Diamond introspection behavior is unchanged.

Clients must handle `NotFound` errors instead of testing an empty record's `exists`
flag. Fully fulfilled or cancelled requests are deleted, so subsequent
`getFulfillmentRequest` calls revert with `FulfillmentRequestNotFoundError`.

New pricing vectors require `1 <= priceFixDuration <= 86,400` seconds. Step pricing
projects to the end of the current interval; the one-day maximum bounds the
lookahead. This admission check does not rewrite vectors already in storage.

## Vault boundary

The Diamond has five reusable vault kinds: `Fee`, `Proceeds`, `Liquidity`,
`BufferReserve`, and `Haircut`. Each vault instance has one fixed withdrawal destination and
an independent logical balance per ERC-20 token. Tokens remain physically held
by the Diamond.

Anyone may deposit. Fee and Proceeds withdrawals are permissionless; Liquidity,
BufferReserve, and Haircut withdrawals require `DEFAULT_ADMIN_ROLE`. A Haircut
vault holds the managed tokens Prop AMM sells keep instead of burning; it has no
refill target. Withdrawals can only
send to the configured destination. `withdrawConfigurableVault` requires a
nonzero amount; `withdrawAllConfigurableVault` withdraws the selected token's
full logical vault balance and reverts if it is empty. Both paths reject
fee-on-transfer assets through exact balance accounting.

Buffer accrual mints the full
amount to the Diamond and divides that balance between one BufferReserve vault
and two distinct Fee vaults for management and performance fees. Buffer
initialization derives these vault IDs from the managed token and vault role, then
creates independent configurable-vault records. Their withdrawal destinations
are set through the standard configurable-vault update path.

Prop AMM is implemented as a quoter kind rather than a separate facet. Each
instance is bound to one asset/managed-token pair, stores its own configuration and
rolling pressure, and can be shared by both directed permissionless
OfferConfigs for that pair. Its curve prices both directions, as on Solana: a buy
against the asset balance of its destination vault, a sell against its source
vault, each with its own pressure and cadence.

## Managed token issuance

Managed tokens are not pre-minted. The token administrator grants the Diamond
mint and burn authority. Successful `AssetToManaged` settlement mints the quoted
output for the user, while `ManagedToAsset` settlement burns the net
managed-token input before releasing asset liquidity. An offer with a source
vault pays a buy from that vault's managed-token inventory instead, and one with a
destination vault keeps a sell's input there instead of burning it. A Prop AMM sell
without a destination burns only the share of its input it paid for and keeps the
haircut share in its Haircut vault. Permissioned and worker
settlement is direct.
Permissionless settlement routes input as user to settlement account to Diamond,
then routes output as Diamond or mint to settlement account to user. The
settlement account is boss-configured, pre-approves the Diamond for every
supported token, and retains no balance after a successful transaction.

Managed-token instances are independent `ERC1967Proxy` contracts using the UUPS
upgrade mechanism implemented by `ManagedToken`. Each proxy has exactly one
upgrader, so one token can move to a new implementation without changing any
other token. Each proxy also keeps independent metadata, decimals, balances,
operational roles, CCIP administration, and Buffer configuration.

A token's upgrader works like the Diamond's. `initialize` makes the token
administrator the upgrader, stored in its own slot (`upgrader()`). Authority
comes from that slot alone: `_authorizeUpgrade` checks it, and
`hasRole(UPGRADER_ROLE, account)` answers `account == upgrader()`, so a pending
upgrader or a stale role entry holds nothing; the entries are kept in step only
so the role events read correctly. As on the Diamond, a stale entry left by a
migration can hide a `RoleGranted`, so indexers should follow the token's
`Upgrader…` events or read `upgrader()`. The upgrader hands over with `beginUpgraderTransfer(newUpgrader)` (and
`cancelUpgraderTransfer()`), and the new upgrader calls `acceptUpgraderTransfer()`;
acceptance moves the role entry and emits `UpgraderTransferred`. The token's
`DEFAULT_ADMIN_ROLE` keeps every other role, but `grantRole`, `revokeRole` and
`renounceRole` reject `UPGRADER_ROLE` with `UpgraderRoleManagedSeparatelyError`,
so the token administrator has no say over the upgrader once it is set;
`getRoleAdmin(UPGRADER_ROLE)` still reports `DEFAULT_ADMIN_ROLE`, but only
nominally. There is no recovery: a lost upgrader key freezes that token's code. Tokens deployed while
`UPGRADER_ROLE` was an ordinary role are migrated by an upgrade that calls
`migrateUpgrader`; see "Migrating a managed token to the single upgrader" in
[`docs/DEPLOYMENT.md`](DEPLOYMENT.md).

Each token has admin-configurable `maxSupply` and `maxMintAmount` limits through
`setMintLimits`, in token base units; both default to zero (disabled). The token
checks every mint, including CCIP and Buffer, against its local-chain supply cap
and per-mint cap. Combined user and Buffer mints succeed or revert atomically.
See [`docs/BUFFER.md`](BUFFER.md) for accrual and recovery behavior.

The Diamond's `OnReManagedTokenFactoryFacet` deploys and atomically initializes
canonical proxies through the Diamond's block-explorer or Safe interface. Every
factory deployment automatically grants the Diamond mint and burn authority,
registers the token, appends it to the Diamond's deployment registry, and emits
`ManagedTokenDeployed`. The application boss supplies a previously deployed and
validated implementation address for each deployment; the Diamond does not keep
an implementation template. Each existing proxy is upgraded independently by
its upgrader. Externally deployed compatible tokens can still be
registered, but are not reported as Diamond-deployed tokens.

All minted supply is circulating unless governance explicitly registers an
excluded-supply address. Operational vault assets remain physically held by the
Diamond.

`ManagedTokenConfig` uses an explicit `exists` flag, so tokens configured with
zero decimals are distinguishable from unregistered addresses.

Separately, a token may configure the Diamond as its Buffer controller. That
controller has two narrow supply paths: `mintBuffer` always mints to the Diamond
and `burnBuffer` burns only its own balance. Both deliberately skip the
supply-change callback so Buffer settlement cannot recurse. The Diamond updates
the supply baseline explicitly for these operations.

Buffer tokens held by the Diamond are not excluded: they are real supply, count
toward circulating supply and TVL, and participate in future compounding.

Every ordinary token mint and burn synchronously calls
`onBeforeSupplyChange` on the configured Buffer controller before changing
`totalSupply`. The Diamond first settles accrual against the old supply, then
records the expected post-change supply. If the observed supply differs from
the stored baseline, the operation reverts rather than silently accounting from
an incorrect value. See [`docs/BUFFER.md`](BUFFER.md) for the formula,
configuration, and activation sequence.

## Deployment

Deployments and upgrades run through [Gemforge](https://gemforge.xyz), driven by
`gemforge.config.cjs`. `gemforge build` regenerates `src/generated/`, and
`gemforge deploy <target>` diffs the compiled facet ABIs against the on-chain
loupe and applies exactly the cuts that differ. Full workflow, environment
variables, and the multisig upgrade path:
[`docs/DEPLOYMENT.md`](DEPLOYMENT.md).

Because cuts are derived from the facet ABIs, there is no selector manifest and
no domain-interface layer to keep in sync. `src/generated/IDiamondProxy.sol` is
the interface clients, integrations and tests bind to.

Pricers, Quoters, FeeConfigs, vaults, Buffers, and OfferConfigs are explicit
post-deployment configuration transactions.

ERC-165 advertises only interfaces with a stable, standardised id: `IERC165`,
`IDiamondCut`, `IDiamondLoupe` and OpenZeppelin's `IAccessControl`. The
application ABI — including the boss-transfer surface — is discovered through
the loupe. A stored ERC-165 flag is a static bool and cannot track a selector
set that a cut is free to change, so advertising a bespoke application id would
be a claim the diamond cannot keep.
