# Deploying and upgrading the OnRe Diamond

Deployments and upgrades run through [Gemforge](https://gemforge.xyz). Gemforge
diffs the compiled facet ABIs against the on-chain loupe and applies exactly the
cuts that differ, so there is no hand-written deployment script to keep in sync
with the facet set.

## Configured offers

`script/config/<ONRE_ENV>.json` defines named `pricers`, `quoters`, `vaults`,
`feeConfigs`, and `offers`. Each offer explicitly specifies its `managedToken`,
`assetToken`, `direction`, `instanceId`, `access`, `execution`, `enabled`, and references to its components. Names are
configuration references; contract IDs are still derived by `OnReIds`.

- Pricers specify a managed token, `denomination: "usd"`, vector, and activation delay.
- Quoters specify `kind` (`nav`, `navPermissionless`, or `propAmm`) and `instanceId`.
  Prop AMM definitions also specify their exact managed/asset pair and `config`.
- Vaults specify `kind` (`fee`, `proceeds`, `liquidity`, or `bufferReserve`),
  `instanceId`, `withdrawalDestination`, and `refillTargetBps`. Liquidity vaults may
  add `refillShareBps` and `hardWallTargetBps`; both default to zero when absent, and
  other vault kinds reject them. Setup applies them to a vault it creates. For an
  existing vault, setup only checks them and stops on a mismatch; the boss changes
  them separately with `setLiquidityVaultSettings`.
- Fee configs specify `instanceId`, `basisPoints`, `minimumFeeAmount`, and their
  named `feeVault`. Different offers can reference different fee configs and quoters.
  A fee config may add `tokenDecimals` (1 to 18) to bind it to an input-token
  decimals value; absent or zero leaves it unbound. Setup binds a config it creates
  right after creating it, and binds an existing unbound config when the entry asks
  for it, with `setFeeConfigTokenDecimals`. The binding is set once on-chain, so
  setup stops with `Existing fee config tokenDecimals differ from config` when an
  existing config is bound to another value, including when the entry leaves it at
  zero. Before preparing any call, setup checks every offer in the JSON whose fee
  config entry has `tokenDecimals`, including offers a compatibility script does not
  set up. It compares an existing offer's stored input decimals, and a new offer's
  input-token decimals, and stops with `Offer input token decimals differ from its
  fee config tokenDecimals` on a mismatch. It also stops if an existing offer's
  stored decimals no longer equal its token's decimals. The contract does not check
  offers when a config is bound, and setup can only check offers listed in the JSON.
  An offer that exists on-chain but is not in the JSON is not checked: if it uses the
  config with other input decimals, binding stops it at execution. Check the chain for
  such offers before adding `tokenDecimals`. The committed configs leave every fee
  config unbound. See "Binding a fee config to input-token decimals"
  in `OFFER_ARCHITECTURE.md`.
- Offers specify `direction` (`assetToManaged` or `managedToAsset`), an `instanceId`
  that identifies the offer within its directed pair, `access` (`permissioned`,
  `permissionless`, or `whitelisted`), and `execution` (`instant` or `worker`; a
  whitelisted offer must be `instant`). A whitelisted offer may add `whitelist`, an
  array of addresses: setup adds each one missing from the offer's on-chain
  whitelist with `addToWhitelist`, right after creating the offer when it is new. It
  never removes an entry; an address dropped from the array stays listed until the
  boss calls `removeFromWhitelist`. Other access modes reject the key. The older `flow` key
  is still accepted on its own and means the offer created before instance IDs:
  `permissioned` is instance 0, `permissionless` instance 1, and `worker` instance 2,
  with `worker` being permissionless. `sourceVault` and `destinationVault` name the
  offer's output and input custody, liquidity-kind vaults, `"none"` when absent; one
  of them may be omitted and then reads `"none"`. Sells require a source. When an
  existing offer's references or any of its vaults differ, setup sends one
  `updateOfferConfigReferences` with all of them.
  The older `liquidityVault` key is still accepted on its own with its old meaning:
  a sell's source, or a buy's destination. Giving it with either new key is an error.
  See "Source and destination custody" in `OFFER_ARCHITECTURE.md`.
  `haircutVault` names the vault of kind `haircut` that keeps the haircut share of a
  Prop AMM sell without a destination; it is optional in the config and reads
  `"none"` when omitted. Exactly those sells need one, and creating such an offer
  without it reverts with `HaircutVaultRequiredError`; every other offer must omit
  it. It is part of the references setup compares and updates. Each committed
  config defines a `haircut` vault, with the withdrawal destination of its other
  vaults, and names it on its Prop AMM sell. See "Haircut vault: burning only the
  paid share" in `OFFER_ARCHITECTURE.md`. To give a deployed offer its Haircut vault,
  follow "Prop AMM sells and the Haircut vault" below rather than running setup.
  Each offer requires an explicit `enabled` boolean; setup reconciles that state on-chain.

A named pricer reference must match the offer's managed token and its canonical
on-chain USD pricer identity (instance 0). Setup configs create offers on the
canonical pricer; another instance is created with `createPricerInstance` and
selected with `setOfferPricer`. Any quoter suits any access and execution; a `propAmm`
quoter must match the offer's pair, and `navPermissionless` is a deprecated alias
of `nav`. Repeated component IDs and repeated directed token-pair/instance
identities are rejected, even under different configuration names. Setup also
refuses an `instanceId` whose live offer has a different access or execution.
Separate quoter/fee instances need separate instance IDs.

Production (`ethereum-mainnet-live`) contains two permissionless NAV buy offers using
native Ethereum [USDC](https://developers.circle.com/stablecoins/usdc-contract-addresses)
and [USDG](https://docs.paxos.com/guides/stablecoin/usdg/mainnet). They reference the
same `onyc-usd` pricer, `nav-permissionless` quoter, `buy-fee` config, and `proceeds`
vault. These references are independent per offer and can be changed separately.
Both buys use `liquidityVault: "none"`; proceeds/fees are accounted per token.

Production also defines `onyc-to-usdg-prop`: a permissionless `managedToAsset`
offer referencing `onyc-usd`, its own `usdg-prop-amm` quoter, a new `usdg-prop-fee`
config at 30 bps, a new `usdg-prop-proceeds` vault, and `usdg-liquidity`. The fee is
charged in ONyc. The liquidity vault has refill target zero, so it must be funded
explicitly; no automatic refill is configured. The Prop AMM parameters are the
values from the existing sell script: 300-second epochs, curve exponent 19000,
cadence threshold 20, cadence wave 2000, wall sensitivity 20000, and peg haircut
3650. Sell input is burned after its fee, USDG is paid from liquidity, and sell
pressure is recorded in this separate quoter instance.

All three production offers currently have `"enabled": false` in their individual
entries under `offers`. Base Sepolia and mainnet-test offers remain enabled.
Setup disables existing active offers when configured false, and enables existing
disabled offers only when explicitly configured true. Missing offers are created
and then disabled: the current contract always creates offers enabled. **Execute
all prepared creation and disable calls in one atomic Safe MultiSend batch** so
new offers cannot be traded between creation and disabling. Separate transactions
would leave a temporary active window.

`DisableOffer.s.sol` takes an on-chain offer ID and prepares
`setOfferConfigEnabled(offerId, false)` if needed. It does not edit the JSON.
Keep `enabled: false` there to preserve the disabled state on subsequent setup runs.

The pricing baseline matches both Solana production offers observed at slot
461251574: `baseTime=1789776000`, `basePrice=1146935367`, `apr=104555`, and
`priceFixDuration=86400`. EVM rejects historical activation times. A pricer's
`vector.startTime=0` prepares activation at simulation time plus
`activationDelaySeconds` (currently 3600), preserving the Solana baseline.
Execute the Safe batch before the printed activation timestamp; offers configured
as enabled become executable at that time. Regenerate unexecuted batches if their activation passes.

```bash
ONRE_ENV=ethereum-mainnet-live forge script script/SetupOffers.s.sol --rpc-url "$ETH_MAINNET_RPC_URL"
ONRE_ENV=ethereum-mainnet-live forge script script/ApproveSettlementTokens.s.sol --rpc-url "$ETH_MAINNET_RPC_URL"
```

Setup creates missing components in dependency order, reuses matching components,
and updates existing offer references and enabled states to match the configuration.
It does not rewrite shared pricing/fee policies. A matching completed setup emits
no new calls. The legacy buy, permissioned-buy, and Prop AMM sell script names
select matching access/execution/direction/quoter definitions from this same configuration.
The allowance script approves the Diamond for both tokens of each configured
instant permissionless offer, skipping maximum allowances and permissioned, whitelisted
or worker offers.

### Upgrading a deployment created before instance IDs

Offers created by the pair-and-flow model keep their IDs and need one migration
call, `migrateOfferConfigs`, which must run **in the same Safe batch as the cut**,
directly after it:

1. Run `pnpm exec gemforge deploy <target>`. It deploys the new facets and, because
   the mainnet targets set `manualCut`, prints the `diamondCut` calldata instead of
   sending it. The cut replaces the application facets (including `getOfferConfig`,
   whose return layout changes; see below), adds `migrateOfferConfigs`, `createFulfillmentRequestWithApproval`, and the whitelist
   functions, and removes the old `makeOfferConfig` selector, whose parameter struct
   changed.
2. Before the cut executes, run `script/MigrateOfferConfigs.s.sol` with the
   environment's config. It detects through the loupe that the Diamond has no
   `migrateOfferConfigs` yet, so it prints that call's calldata without simulating it
   or checking the result, and logs that it was not simulated. It includes every
   offer in the config that exists on chain and logs the others as not yet created;
   it stops if none exists. An offer that exists on chain but is missing from the
   config file is not migrated: add it to the config first.
3. Build one Safe MultiSend batch: the `diamondCut` call, then the
   `migrateOfferConfigs` call, both to the Diamond. `diamondCut` requires
   `UPGRADER_ROLE` and `migrateOfferConfigs` requires `DEFAULT_ADMIN_ROLE` (the
   boss), so a single Safe sending both must hold both roles. If the roles are held
   by different Safes, the two calls cannot be one batch; then execute the cut and
   the migration back to back and accept that a legacy Worker offer is untradeable
   in between (see below).
4. After the batch, run the script again: it now simulates the call, verifies every
   included offer's stored instance ID, and prepares a call that migrates nothing,
   which confirms the migration is complete.

The migration stores each offer's instance ID and turns a legacy Worker offer into
permissionless + worker. It skips offers that are already current, including every
offer created as Whitelisted, and can be repeated. Permissioned and permissionless
offers keep working between the cut and the migration; a legacy Worker offer does
not. `SetupOffers` refuses to touch an existing offer whose stored instance ID does
not reproduce its ID, with `Existing offer is not migrated; run migrateOfferConfigs
first`, so run setup only after the migration.

The access byte of a legacy offer holds its old flow, and value 2 now means
`Whitelisted`. A legacy Worker offer that is not migrated therefore reads as a
Whitelisted offer with Instant execution and an empty whitelist. It no longer
fails loudly when read, as it did before Whitelisted existed: it reads cleanly
and every trade is refused, `takeOffer` and `previewExecution` with
`NotWhitelistedError`, worker request creation and fills with
`InvalidFlowQuoterError`. Cancelling its open requests still works. `addToWhitelist`
refuses it with `OfferConfigMigrationRequiredError`, so it cannot be opened by
mistake as a whitelisted instant offer; after the migration it is permissionless +
worker again and its open requests can be filled.

`getOfferConfig(bytes32)` keeps its selector, `0x87982501`, but returns a
different layout after the cut: the stored `OfferConfig`, eighteen static words,
instead of the twelve-word view. `instanceId` and `execution` now follow
`direction`, so every later field moves, the former `liquidityVaultId` is named
`sourceVaultId`, and `pressureQuoterId`, `pricerId`, `destinationVaultId` and
`haircutVaultId` are appended. A client still on the old ABI either fails to decode the result
after the cut or gets wrong values, depending on how strict its decoder is (for
example, the old layout expects the booleans `enabled` and `exists` in words where
the new layout carries other fields), so it must not be relied on either way. A
client that decodes with the new ABI fails against a Diamond that is not cut yet. The frontend, the backend, and the Java
bindings must therefore move to the new ABI together with the upgrade.

The scripts of this version that decode `getOfferConfig` need the cut Diamond and
revert against an older one: `DepositLiquidityVault`, and every script built on
`OfferSetup` once one of its offers exists (`SetupOffers`, `AssetToManagedOffer`,
`AssetToManagedPermissionedOffer`, and `PropAmmManagedToAssetOfferMainnet`).
`MigrateOfferConfigs` only checks before the cut that the call succeeds or reverts
with `OfferConfigNotFoundError`, without decoding it, so it works on both; it reads
the new layout only after the cut, to verify. `DisableOffer` never reads the offer:
it simulates `setOfferConfigEnabled(offerId, false)`, which is unchanged by the
cut, so it works on either version. An offer that is already disabled ends it with
a log and no transaction; any other failure stops it with the Diamond's error.

The `OfferConfigCreated` and `OfferExecuted` events rename their `flow` field to
`access` and carry the offer's access in it (`0` Permissioned, `1` Permissionless,
`2` Whitelisted). Its position, its `uint8` encoding and its indexing are
unchanged. Code that reads the field by name from the ABI, such as the generated
Java event classes, must use `access`. In the legacy `flow` field `2` meant a
worker offer; read execution from `getOfferConfig` or `OfferConfigModeSet` instead.
The `OfferExecuted` topic is unchanged, so its raw log decoding is unaffected.

The two admin events `OfferConfigCreated` and `OfferConfigReferencesUpdated` gain
`bytes32 destinationVaultId` and then `bytes32 haircutVaultId` as new last fields,
not indexed, after `sourceVaultId` (the field that held `liquidityVaultId`). Their
topics change, so an indexer of either event needs the new ABI and must match both
the old topic for logs before the cut and the new one after it:

| Event | Topic before the cut | Topic after the cut |
| --- | --- | --- |
| `OfferConfigCreated` | `0x31e9ba6df02f513baaffb3144815580e6377084abf68add3cae67b75571a5c5c` | `0x352046f9fd9b32d2d7a765c498c591042f09253595d0109fc2c952988bfac28c` |
| `OfferConfigReferencesUpdated` | `0x4a9e16bbcd2e8a7e1e6a62fad7e4fdabffb077c90c6c230bf690be5b622f8380` | `0xb248378314a8de66fb5210a170012cb5441168b52301d1a1cd59169fece4e009` |

A Diamond cut to the custody change alone, without the Haircut vault, emits the
intermediate topics `0x02866bf68830a290d2a5d4a2eeda09f62e858da2aa7051f0eab1597641753657`
and `0x55e1fca3f448e88b783db23f44b65fa9b976351066dfbfbd1c2c0aabd79ad93c`, and
its `getOfferConfig` returns seventeen words.

The cut also adds `addToWhitelist`, `removeFromWhitelist`, and `isWhitelisted`.
The whitelist is a new mapping appended at the end of the application storage, so
no existing state moves and no initializer is needed.

The cut splits each offer's liquidity vault into a source and a destination vault
(see "Source and destination custody" in `OFFER_ARCHITECTURE.md`). The old slot
becomes the source vault, which is right for every sell. A buy that named a
liquidity vault for refills would instead pay its output from that vault's
managed-token inventory and, with none, revert every trade. Therefore:

- Before the cut, read every deployed buy offer on chain and check that its
  liquidity vault is zero. For any that is not, add one call to the cut's Safe
  batch, after `diamondCut`:
  `updateOfferConfigReferences(offerConfigId, quoterId, feeConfigId, proceedsVaultId, 0, oldVault, 0)`
  with its current quoter, fee config and proceeds vault. It clears the source and
  makes the old vault the destination. Ethereum mainnet has no such offer; the fork
  rehearsal asserts it.
- Discard and rebuild every Safe transaction prepared before the cut that calls
  `updateOfferConfigReferences` or `makeOfferConfig`. Both selectors change, and a
  call with an old selector finds no facet and reverts:
  `updateOfferConfigReferences` takes both custody vaults and then the Haircut
  vault as its last three arguments, so its selector goes from `0x937e47d8` to
  `0x4701bd20`. The `makeOfferConfig` parameter struct gained
  `destinationVaultId` and `haircutVaultId`, so its selector goes from
  `0x1dc58eb8` to `0x58fd8082`. (The custody change alone had `0xcf205f63` and
  `0xae7cfefa`; those are gone as well.)

`test/fork/OnReOfferUpgradeFork.t.sol` rehearses both steps against the live
mainnet Diamond when `ETH_MAINNET_RPC_URL` is set, and checks that the live offers
return the same views, previews, trade outputs and managed-token supply afterwards,
and that a trade writes the same values into the existing fields of its Prop AMM
tracker.

### Upgrading a Diamond to the single upgrader

A Diamond deployed before the single upgrader has `UPGRADER_ROLE` as an ordinary
role, possibly held by several accounts, no `upgrader()` slot, and a
`DiamondCutFacet` whose check reads the role entries. The cut that installs this
code must do three things at once: install the new facets, replace `diamondCut`
with the current `DiamondCutFacet` (which checks the upgrader slot), and run
`OnReUpgraderMigrationInit.migrateUpgrader`, which makes the account executing the
cut the single upgrader. From then on only that slot authorizes a cut or a
transfer. Gemforge can only pass an upgrade initializer without arguments, and it
never replaces the core `diamondCut` selector, so
`script/PrepareUpgraderMigrationCut.s.sol` adds both to the cut Gemforge prints:

1. Choose the executor, the account that will execute the cut and become the
   upgrader. On mainnet that is the upgrade Safe
   (`0x7ef04D8026B553D7aB16c6D4F91878F5345e142B`), today the Diamond's only
   `UPGRADER_ROLE` holder; it can hand over to the upgrade timelock afterwards.
   The upgrade timelock can be the executor instead if the boss grants it the
   role first; the script adds that grant to the Safe batch if the executor lacks
   it (the Safe must then be the boss).
2. List the other current `UPGRADER_ROLE` holders from the Diamond's history: all
   `RoleGranted` logs (topic
   `0x2f8788117e7eff1d82e926ec794901d17c78024a50270940304540a733656f0d`) whose
   `role` is `keccak256("ONRE_UPGRADER_ROLE")`
   (`0x939c887f7c1dda1b1717c782d057e203acdd2785d91c08b1ce089ce2a39a69b6`), kept if
   `hasRole` still reports them. The list is housekeeping, not security: the
   migration revokes those entries so `RoleRevoked` records the end of each old
   holder, but a holder left out, or granted by the boss after the list was taken,
   keeps only a stale entry that authorizes nothing and that `hasRole` ignores. A
   listed address without an entry (for instance one that renounced while the cut
   was queued) is skipped, so a stale list cannot block the cut. Because such a
   stale entry can survive, `RoleGranted` and `RoleRevoked` for `UPGRADER_ROLE` are
   not a reliable record of who holds it: if a left-out holder later becomes the
   upgrader through a transfer, `UpgraderTransferred` fires but `RoleGranted` does
   not. Indexers should follow `UpgraderTransferStarted`,
   `UpgraderTransferCancelled` and `UpgraderTransferred`, or read `upgrader()`.
3. Run `pnpm exec gemforge deploy <target>`. It deploys the changed facets and
   prints the `diamondCut` calldata without an initializer.
4. Run the script with that calldata, the executor and the list:

   ```bash
   ONRE_ENV=ethereum-mainnet-live forge script script/PrepareUpgraderMigrationCut.s.sol \
     --sig "run(bytes,address,address[])" <cutCalldata> <executor> "[<holder>,...]" \
     --rpc-url "$ETH_MAINNET_RPC_URL"
   ```

   It refuses a cut that already has an initializer or already touches
   `diamondCut`, records the Safe transactions (the `DiamondCutFacet` and
   `OnReUpgraderMigrationInit` deployments through the CREATE2 factory if they are
   not deployed yet, and the grant if needed), appends the Replace of
   `diamondCut` (unless an earlier cut already routed `diamondCut` to that same
   facet, as a cut that installed it without the migration would have), and
   simulates the migration cut as the executor. On the
   simulated result it proves that the executor is `upgrader()` with nothing
   pending; that the boss's `grantRole` and `revokeRole` of `UPGRADER_ROLE` and the
   upgrader's `renounceRole` revert; that a cut by the boss, by any listed holder
   or by an outside address reverts; that `diamondCut` runs the current
   `DiamondCutFacet`; and that the role functions, the upgrader getters and the
   transfer functions all run the current `OnReAccessControlFacet`. A cut that
   misses any of these, such as one that adds the upgrader functions but leaves
   the old `grantRole`, fails the script. It then prints the cut for the
   executor. With a timelock as executor, schedule and execute that call through
   the timelock. The CREATE2 deployments are ordinary factory calls, so if anyone
   deploys the same artifact at that address between preparing and executing the
   batch, the queued deployment reverts and the batch must be regenerated (the
   script then reuses the deployed contract).
5. Execute the Safe transactions, then the cut. If the cut also needs
   `migrateOfferConfigs` (above) and the executor is not the boss Safe, the two
   cannot be one batch; execute them back to back.

The initializer reverts with `NoChangeError` once the Diamond has an upgrader, so
it cannot run twice and never runs on a Diamond deployed with the single
upgrader. It also reverts with `DiamondCutFacetNotCurrentError` unless, after the
cut's facet changes, `diamondCut` runs exactly the current `DiamondCutFacet` code
(it compares the facet's code hash with one fixed in its own code), so a
hand-assembled cut that keeps the old `diamondCut`, which an unlisted old holder
could still pass, reverts as a whole and can be retried. Called directly instead
of through a cut, it reads its own empty storage, finds no `diamondCut` facet,
and reverts. If a cut installs the new facets without it, nobody is the
upgrader yet and the slot is zero: then, and only then, the old role entries
still decide who may cut, as before, so the Diamond is not frozen. Nobody can
start a transfer, the boss can no longer grant the role, and a later cut by an
old holder can run the migration.

After the migration the boss cannot grant, revoke or take over `UPGRADER_ROLE`.
Later hand-overs, such as from the upgrade Safe to the timelock, go through
`beginUpgraderTransfer` by the current upgrader and `acceptUpgraderTransfer` by
the new one. A freshly deployed Diamond needs none of this: its proxy constructor
installs the current `DiamondCutFacet` and sets the upgrader slot.

`test/OnReUpgraderMigration.t.sol` runs the migration cut on a Diamond built from
the previous proxy, cut facet and access-control code. The fork rehearsal runs
Gemforge's cut through the script on the live mainnet Diamond, executed by the
upgrade Safe, with the holder list read from its `RoleGranted` logs since its
deployment (block 26,233,811). Those logs need an RPC that serves history:
`eth_getLogs` is read in ranges of `ONRE_LOGS_BLOCK_RANGE` blocks (default
10,000), from `ONRE_LOGS_RPC_URL` if set, else from `ETH_MAINNET_RPC_URL`, and a
refused range fails the test. A non-archive endpoint such as
`https://ethereum.publicnode.com` can serve the fork but not the logs; run it as,
for example:

```bash
ETH_MAINNET_RPC_URL=https://ethereum.publicnode.com ONRE_LOGS_RPC_URL=<archive RPC> \
  forge test --match-path 'test/fork/*' --threads 1 --fork-retries 10 --fork-retry-backoff 3000
```

### Prop AMM sells and the Haircut vault

After the cut, a Prop AMM sell without a destination burns only the share of its
net input it paid for and keeps the rest in its Haircut vault (see "Haircut vault:
burning only the paid share" in `OFFER_ARCHITECTURE.md`). A deployed offer has no
Haircut vault: its new slot reads zero, and such an offer keeps burning its whole
net input, exactly as before the cut, so its users notice nothing. It is not
rejected, unlike on Solana, where such an offer cannot exist. New offers and every
reference update must name a Haircut vault for these sells.

On Ethereum mainnet `onyc-to-usdg-prop` (`0x86092dbbf68dd31d80637436a5709cacee0b8dfc80749269d769089ca48b1535`)
is such an offer according to `script/config/ethereum-mainnet-live.json`; the fork
rehearsal logs every live one. To start keeping its haircut after the cut and the
migration, the admin Safe executes one hand-built batch of two calls:

1. `createConfigurableVault(4, 0, <withdrawal destination>, 0)`: kind 4 is
   `Haircut`, so the vault ID is `OnReIds._configurableVaultId(Haircut, 0)`.
2. `updateOfferConfigReferences(offerConfigId, quoterId, feeConfigId, proceedsVaultId, sourceVaultId, 0, haircutVaultId)`,
   with `quoterId`, `feeConfigId`, `proceedsVaultId` and `sourceVaultId` copied
   from the offer's current on-chain references (read them with
   `getOfferConfig(offerConfigId)` just before building the batch), destination
   zero, and the new vault's ID.

This is the default procedure for a haircut-only change: it touches nothing but
the new vault and that one reference, and leaves every offer's enabled state and
other references as they are. Until it executes, the sell burns its whole net
input as before. `test_SafeGivesLivePropAmmSellsAHaircutVault` in the fork
rehearsal runs this batch against the live Diamond and checks the paid-share burn
on the live pair.

Setup with the committed config proposes the same two calls, because the config
defines a `haircut` vault and names it on the offer, but it is only an alternative
and needs care. Setup reconciles every offer in the config to it, not just the
Haircut vault: it disables an enabled offer whose config entry says
`"enabled": false` (the committed `ethereum-mainnet-live.json` says so for all
three offers), and it replaces any reference that differs from the config. Before
running it, make the config match the live state (enabled flags, quoters, fee
configs and vaults), and check every call it proposes, not only the two above.

A Haircut vault is withdrawn only by an account with `DEFAULT_ADMIN_ROLE` (the
admin Safe), to its configured destination, with `withdrawConfigurableVault` or
`withdrawAllConfigurableVault(haircutVaultId, managedToken)`.

### Prop AMM buys on the curve

After the cut a Prop AMM prices buys on its curve too, against the asset balance
of the buy's destination vault (see "Prop AMM pricing" in `OFFER_ARCHITECTURE.md`).
A Prop AMM buy must therefore name a destination: `makeOfferConfig` and
`updateOfferConfigReferences` revert with `LiquidityVaultRequiredError` for one
without it, so a setup config with a `propAmm` buy must give it a
`destinationVault` and fund that vault with the asset before the buy can trade.
Sells are priced exactly as before.

Before the cut, on every deployment, list the Prop AMM buy offers (`AssetToManaged`
offers whose quoter has kind `PropAmm`) and check each one's destination vault:

- A buy with a destination switches to curve pricing at the cut. Fund that
  destination with the asset before the cut: while it is empty the buy reverts
  with `InsufficientLiquidityError`.
- A buy without a destination keeps its NAV quote and its effect on sell pressure
  until the Safe gives it one. The first `updateOfferConfigReferences` call on such
  an offer must attach a destination, even when it only changes another reference
  such as the proceeds vault or the fee config; it reverts with
  `LiquidityVaultRequiredError` otherwise. Attaching the destination switches the
  buy to curve pricing.

Mainnet has no Prop AMM buy: its live offers are four NAV buys and one Prop AMM
sell. The fork rehearsal asserts that no live Prop AMM buy has a destination
before the cut, logs any live one without a destination, and compares its results
across the cut.

Each Prop AMM tracker gains two fields, appended to its stored struct: the buy
count packs into the free bytes after `assetToken` and the previous net buys take
a new slot, so live trackers read zero in both and need no migration.
`getPropAmmState(bytes32)` keeps its selector, `0xfb955a85`, and returns two more
trailing words, `currentBuyTradeCount` and `previousNetBuyValueStable`: fifteen
words instead of thirteen. Decoders of the old shape that check the return length
must be updated. No event, error or other selector changes.

The same cut adds `setFeeConfigTokenDecimals`. Existing fee configs read
`tokenDecimals == 0` (unbound) and keep serving every offer that uses them, so no
migration is needed. `getFeeConfig` returns one more trailing word, `tokenDecimals`;
decoders of the old six-field shape that check the return length must be updated.
The setup scripts decode the new shape, so run them only after the cut. Binding the
live configs is a separate, later step: add `tokenDecimals` to their entries and run
setup. A config can only be bound if every offer that uses it has those input
decimals.
Execute setup calls from the admin Safe and allowance calls from the settlement
Safe. Neither script broadcasts. There are no top-level token defaults: the
token pair comes from each offer, and the pricer/quoter pair bindings are explicit.

To fund the configured USDG liquidity vault, use its offer name and an amount in
USDG base units (the example is 10,000 USDG with six decimals):

```bash
ONRE_ENV=ethereum-mainnet-live forge script script/DepositLiquidityVault.s.sol --sig "run(string,uint256)" "onyc-to-usdg-prop" 10000000000 --rpc-url "$ETH_MAINNET_RPC_URL"
```

The deposit script reads that offer's asset token and the liquidity vault that
holds it (a sell's source, or a buy's destination), checks the live offer's vault
reference, requires the admin Safe to already hold
the funds, and prints any needed approval followed by the deposit call. It does
not mint tokens, and funding is separate from offer creation.

The remaining operations use the same Safe simulation and calldata output:

```bash
ONRE_ENV=ethereum-mainnet-live forge script script/SetSettlementAccount.s.sol --rpc-url "$ETH_MAINNET_RPC_URL"
ONRE_ENV=ethereum-mainnet-live forge script script/DisableOffer.s.sol --sig "run(bytes32)" <offerId> --rpc-url "$ETH_MAINNET_RPC_URL"
ONRE_ENV=ethereum-mainnet-test forge script script/DeployManagedToken.s.sol --sig "run(string,string,uint8,bytes32)" "Test Token" "TEST" 9 0x0000000000000000000000000000000000000000000000000000000000000001 --rpc-url "$ETH_MAINNET_RPC_URL"
```

Settlement updates and disabling an offer emit no calls when already applied.
Token deployment accepts metadata and the implementation's CREATE2 salt as arguments;
choose an unused salt. It prints the implementation deployment and Diamond token
creation calls for the configured admin Safe. The simulated token address depends
on the Diamond nonce when the batch executes. The Safe becomes the token
administrator and the token's single upgrader; the script checks `upgrader()`.
To hand the upgrader to the upgrade timelock afterwards, the Safe calls
`beginUpgraderTransfer(timelock)` on the token and the timelock calls
`acceptUpgraderTransfer()`.

## Base Sepolia BUFFER initialization

`script/config/base-sepolia.json` contains the `buffer` configuration. Its three
vault references point to entries under `vaults` with `bufferManagedToken` set.
These vault IDs derive from the managed token and BUFFER role, independently of
normal offer vault IDs. Offer setup skips unused BUFFER vault definitions.

```bash
ONRE_ENV=base-sepolia forge script script/InitializeBuffer.s.sol --rpc-url "$BASE_SEPOLIA_RPC_URL"
```

This script requires a fresh BUFFER and rejects other environments. It initializes
the reserve, management-fee, and performance-fee vaults, assigns their configured
withdrawal destinations, and applies the configured controller, gross APR, and fees.
The current gross APR is 20%, with management fee 300 bps, performance fee 500 bps,
and the performance-fee high-watermark policy enabled. Supply and watermark baselines come from chain state.

Execute the printed calls together from the configured Safe. The
`setBufferController` call targets the **managed token**, with the Diamond as its
argument; the other initialization calls target the Diamond. Simulation prints
calldata and does not broadcast transactions. An existing BUFFER is left untouched
because initialization reverts rather than resetting it.

## Quick start

```bash
cd evm
pnpm install --frozen-lockfile
cp .env.example .env         # fill in the values

pnpm build                   # regenerates src/generated, then runs forge build
forge test

anvil &                      # in another shell
pnpm deploy:local
```

## Deployment wallet

The `testnet` and `mainnet` targets sign with an encrypted Foundry keystore
rather than a plaintext key in `.env`:

```bash
cast wallet import deployer --interactive   # once: paste the key, choose a password
pnpm gemforge deploy testnet                # prompts for the keystore password
```

Set `ONRE_DEPLOYER_ACCOUNT` to use a keystore with another name. For CI, set
`CAST_UNSAFE_PASSWORD` to skip the prompt. `PRIVATE_KEY`, if set, bypasses the
keystore. Do not run a real deploy with `-v`: its trace output prints the
decrypted key. Dry runs (`--dry`) sign with a throwaway key instead, so they
need no password and are safe to run verbosely.

## Commands

| Command | What it does |
| --- | --- |
| `gemforge build` | Writes `src/generated/`, then runs `commands.build` (`forge build --sizes src`) |
| `gemforge deploy <target>` | Deploys a new diamond, or upgrades an existing one |
| `gemforge deploy <target> --dry` | Prints the cuts without sending anything (`pnpm deploy:testnet:dry` adds `-v` for per-selector detail) |
| `gemforge deploy <target> --new` | Forces a fresh diamond at a new address |
| `gemforge query <target>` | Lists on-chain facets and selectors, flagging unrecognized ones |
| `gemforge verify <target>` | Verifies the diamond and its facets on the block explorer |

Targets are `local`, `testnet` (Base Sepolia) and `mainnet`, defined in
`gemforge.config.cjs`.

`gemforge build` must run before `forge test`: the test helper deploys through
`src/generated/DiamondProxy.sol` and `src/generated/LibDiamondHelper.sol`, which
are generated and git-ignored. `pnpm test` does both in order.

## What a fresh deployment does

1. Deploys `DiamondProxy` through Gemforge's CREATE3 factory. The address is
   derived from `(deployer, ONRE_CREATE3_SALT)`, so the same pair produces the
   same diamond address on every chain.
2. The proxy constructor installs `DiamondCutFacet` and `DiamondLoupeFacet`,
   registers the ERC-165 ids, and makes the deployment wallet the upgrader
   (with its `UPGRADER_ROLE` entry) so it can sign the next step.
3. Deploys the eleven application facets and `OnReDiamondInit`.
4. Sends one `diamondCut` that adds every application selector and delegatecalls
   `OnReDiamondInit.init` with `initArgs`.
5. `init` seeds boss/admin/worker and the approvers, and makes `ONRE_UPGRADER`
   the single upgrader in place of the deployment wallet, which loses its
   `UPGRADER_ROLE` entry — unless the deployer *is* `ONRE_UPGRADER`. It also
   drops any upgrader transfer the deployment wallet started before `init`.

Step 5 is the one to keep in mind: **after a fresh deployment, the deployment
wallet can no longer upgrade the diamond** unless it was named as
`ONRE_UPGRADER`, and nobody, the boss included, can give it back except the
upgrader through `beginUpgraderTransfer` / `acceptUpgraderTransfer`. For local and testnet iteration, set `ONRE_UPGRADER` to the
deployment wallet. For mainnet, set it to the upgrade multisig.

## Registering a managed token

Managed tokens are issued and redeemed by the Diamond; they are not pre-minted.
Deploy and verify a `ManagedToken` implementation before deploying its first
proxy. The Diamond does not store a default implementation address.

After verifying the Diamond, connect the application boss through the block
explorer's **Write Contract** page and call `deployManagedToken` with the
previously deployed implementation address, name, symbol, decimals, token
administrator, CCIP administrator, and any additional initial minters and
burners. The facet validates the implementation, atomically deploys and
initializes an `ERC1967Proxy`, grants the Diamond mint and burn authority,
registers the token, records it in the Diamond's deployment registry, and emits
`ManagedTokenDeployed`. No per-token proxy bytecode, initializer transaction,
role-grant transaction, or registration transaction is required.

Each managed token upgrades independently. Its single upgrader, `upgrader()`,
calls `upgradeToAndCall(newImplementation, data)` on that token proxy; the token
administrator becomes the upgrader at initialization, and later hand-overs go
through `beginUpgraderTransfer` by the current upgrader and
`acceptUpgraderTransfer` by the new one. The token administrator cannot grant,
revoke or take over the token's `UPGRADER_ROLE`. Other managed tokens remain on
their current implementations. For a later factory deployment, the application
boss supplies whichever verified implementation that new proxy should use
directly to `deployManagedToken`. The factory accepts any implementation that
passes its checks, including one built before the single upgrader; such a token
starts without `upgrader()` and is migrated as below.

### Migrating a managed token to the single upgrader

A token deployed before the single upgrader has `UPGRADER_ROLE` as an ordinary
role, granted to its token administrator at initialization and possibly to other
accounts since, and no `upgrader()` slot. Its upgrade to the current
`ManagedToken` must call `migrateUpgrader(otherHolders)` in the same
`upgradeToAndCall`, which makes the account executing the upgrade (an old
holder) the single upgrader. From then on only that slot authorizes an upgrade or
a transfer, and `hasRole(UPGRADER_ROLE, ·)` answers from it.
`script/MigrateManagedTokenUpgrader.s.sol` builds that upgrade:

1. Choose the executor. On mainnet ONyc's only holder is the boss Safe
   (`0xbD590530dC8AD7427a526Bd071e4f3B6047B605E`), which is also its token
   administrator; it can hand the upgrader to the upgrade timelock afterwards.
   The timelock can be the executor instead if the token administrator grants it
   the old role first; the script adds that grant to the Safe batch if the
   executor lacks it (the Safe must then be the token administrator).
2. List the other current holders from the token's history: all `RoleGranted`
   logs (topic
   `0x2f8788117e7eff1d82e926ec794901d17c78024a50270940304540a733656f0d`) whose
   `role` is the token's `keccak256("UPGRADER_ROLE")`
   (`0x189ab7a9244df0848122154315af71fe140f3db0fe014031783b0946b8c9d2e3`), kept if
   `hasRole` still reports them. The list is housekeeping, not security: the
   migration revokes those entries so `RoleRevoked` records the end of each old
   holder, but a holder left out keeps only a stale entry that `hasRole` ignores
   and that authorizes nothing. A listed address without an entry is skipped, so
   a holder renouncing while the upgrade is queued cannot block it. As on the
   Diamond, follow the `Upgrader…` events, not `RoleGranted`, for who holds it.
3. Run the script with the token, the executor, the list and a CREATE2 salt for
   the implementation (reusing a salt reuses an implementation already deployed
   there, so several tokens can share it):

   ```bash
   ONRE_ENV=ethereum-mainnet-live forge script script/MigrateManagedTokenUpgrader.s.sol \
     --sig "run(address,address,address[],bytes32)" <token> <executor> "[<holder>,...]" <salt> \
     --rpc-url "$ETH_MAINNET_RPC_URL"
   ```

   It records the Safe transactions (the implementation deployment if needed and
   the grant if needed), simulates the upgrade as the executor, verifies that the
   executor is `upgrader()` with nothing pending and that no listed address
   holds the role, and prints `upgradeToAndCall` for the executor. With a
   timelock as executor, schedule and execute that call through the timelock.
4. Execute the Safe transactions, then the upgrade.

`migrateUpgrader` is a version-2 reinitializer: it runs once per proxy, reverts
on a token initialized with the single upgrader, and reverts on the
implementation itself. It also reverts with `NoChangeError` when an upgrader is
already set.

**Always use the atomic `upgradeToAndCall(implementation, migrateUpgrader(...))`.**
A token upgraded to the current implementation without the call has no upgrader:
nobody can upgrade it, the token administrator can no longer grant the role, and
the slot is zero, so the old role entries still decide `hasRole`. In that state
any account that still holds an old entry can call `migrateUpgrader(otherHolders)`
directly and become the sole upgrader, and nobody else can; once the slot is set,
nobody can call it again. That is the recovery path: the old holders already had
full upgrade power, so it gives them nothing new, but the first of them to call
it wins. Run the script as usual for such a token: it detects the state and
prints the direct `migrateUpgrader` call for the executor, which must already
hold an old entry.

`test/ManagedTokenUpgraderMigration.t.sol` runs the migration on a proxy built
from the previous token code. `test/fork/ManagedTokenUpgraderFork.t.sol` runs the
script on the live ONyc token, executed by the Safe, with the holder list read
from its `RoleGranted` logs since its deployment (block 26,234,364; see the fork
rehearsal above for the RPC the logs need), checks that every existing storage
slot, balance and role is unchanged, and hands the upgrader to a timelock.

For an externally deployed compatible token, its token administrator must call
`grantMintAndBurnRoles(diamond)` and the application boss must call
`registerManagedToken(managedToken)`. Tokens deployed through the Diamond facet
already have both permissions and are already registered. A missing mint role
makes `AssetToManaged` execution revert atomically, and a missing burn role makes
`ManagedToAsset` execution revert atomically.

The Diamond accepts ManagedToken deployments configured with 0 through 18
decimals. Larger values remain valid at the standalone token layer but cannot be
registered because the Diamond's fixed-point arithmetic is bounded to 18 decimals.

Before enabling permissionless offers, the application boss calls
`setPermissionlessSettlementAccount(account)`. That dedicated account must
approve the Diamond for every input and output token used by permissionless
offers, normally with `type(uint256).max`. A permissionless trade then routes
input as user to settlement account to Diamond and output as Diamond or mint to
settlement account to user. The account is a transient hop, not an inventory
source, and its token balances are unchanged after successful settlement.

## What an upgrade does

`gemforge deploy <target>` on an existing deployment reads `facets()` from the
diamond, compares each live facet's deployed bytecode against the freshly
compiled artifacts, and resolves the difference into Add / Replace / Remove
cuts. It redeploys only the facets that actually changed.

Because `foundry.toml` sets `bytecode_hash = "none"` and `cbor_metadata = false`,
compiled bytecode is deterministic — a comment-only edit produces no cut.

`diamond.protectedMethods` in `gemforge.config.cjs` lists the `diamondCut`,
loupe, and standard `IAccessControl` selectors, which Gemforge will never
remove. Protecting `IAccessControl` keeps the static ERC-165 declaration
truthful if the access-control facet is accidentally omitted from a build;
replacing that facet remains possible. `LibDiamond` independently refuses to
remove the `diamondCut` selector on-chain.

The initializer does **not** re-run on an upgrade. When a cut needs storage
migration, pass one explicitly:

```bash
pnpm exec gemforge deploy mainnet \
  --upgrade-init-contract MyMigration --upgrade-init-method migrate
```

## Mainnet: upgrading through the multisig

Cuts require the single upgrader (the only `UPGRADER_ROLE` holder), which on
mainnet is a multisig or the upgrade timelock rather than a hot key. The `mainnet` target therefore sets `upgrades.manualCut`, so Gemforge
deploys the new facets and then **prints** the `diamondCut` calldata instead of
sending it:

```
Diamond: 0x...
Tx data: 0x1f931c1c...
```

Submit that calldata to the diamond address from the upgrader (through the
timelock's schedule and execute when the upgrader is a timelock). The first cut
of a Diamond deployed before the single upgrader must also carry the upgrader
migration; see "Upgrading a Diamond to the single upgrader".

To review before deploying anything, run `pnpm exec gemforge deploy mainnet --dry`
first — it resolves and prints the cuts without broadcasting.

## Why the diamond library is our own

`paths.lib.diamond` points at `src/diamond`, not at Gemforge's default
`lib/diamond-2-hardhat`.

The OnRe diamond core is a hardened descendant of
[mudgen/diamond-3-hardhat](https://github.com/mudgen/diamond-3-hardhat): same
storage shape and cut algorithms, but with an ERC-7201 storage namespace,
`UPGRADER_ROLE`-gated cuts instead of an ERC-173 owner, custom errors, checked
`uint32` position casts, an immutable `diamondCut` selector, and strict
init/calldata pairing. Gemforge's default library is diamond-2, which uses a
completely different `selectorSlots` storage layout and an owner-gated cut, so
adopting it would mean giving all of that up.

Gemforge only requires that the path it is given has this shape, which
`src/diamond/contracts/` provides:

```
contracts/Diamond.sol
contracts/libraries/LibDiamond.sol
contracts/facets/{DiamondCutFacet,DiamondLoupeFacet}.sol
contracts/interfaces/{IDiamondCut,IDiamondLoupe,IERC165,IERC173}.sol
```

Two consequences worth knowing:

- **`templates/DiamondProxy.sol`** overrides Gemforge's stock proxy template,
  which assumes an ERC-173 `OwnershipFacet`. Ours installs the two core facets
  and sets the bootstrap upgrader instead. `diamond.coreFacets` omits
  `OwnershipFacet` for the same reason.
- **`interfaces/IERC165.sol` and `interfaces/IERC173.sol`** exist because
  Gemforge's `IDiamondProxy` template — which is *not* overridable — imports
  them from that fixed path. `IERC165.sol` re-exports the OpenZeppelin
  declaration so there is one `IERC165` type in the build. `IERC173` is an empty
  marker: the diamond has no owner, and declaring the interface empty stops the
  generated `IDiamondProxy` from advertising an `owner()` that does not exist.

The core stays under `src/` rather than `lib/` so that `forge build --sizes`,
`forge coverage` and Slither keep treating it as first-party source.

## Deployment records

`gemforge.deployments.json` records the diamond and facet addresses per target.
Commit it — Gemforge reads it to find the existing deployment to upgrade. If it
is missing for a target, `gemforge deploy` treats that target as a fresh
deployment.

## Java bindings

`bindings/java` holds a Gradle build that generates a
[web3j](https://github.com/LFDT-web3j/web3j) wrapper for the diamond from the
merged ABI Gemforge writes to `src/generated/abi.json`, and publishes it as
`com.onre.evm:onre-evm-java:<version>` to this repository's GitHub Packages
Maven registry. The `Java bindings` workflow publishes the version set in
`bindings/java/gradle.properties` on demand; CI only checks that the wrapper
still generates and compiles. See `bindings/java/README.md`.
