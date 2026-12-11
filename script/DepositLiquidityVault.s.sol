// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import {ConfigurableVaultKind, OfferConfig, OfferDirection} from "../src/types/OnReTypes.sol";
import {OfferConfiguration} from "./base/OfferConfiguration.sol";

/// Run with ONRE_ENV, --rpc-url, and --sig "run(string,uint256)" <offerName> <amountInBaseUnits>.
/// Uses the named offer's asset token and the Liquidity vault that holds it: a sell's source, or a
/// buy's destination. The Safe must already hold the funds. It never deposits the managed token, so
/// a buy's source vault is stocked separately with `depositConfigurableVault`.
/// Decodes `getOfferConfig` as the stored `OfferConfig`, so it needs a Diamond cut to this
/// version: against an older one the call returns the shorter legacy view and the script reverts.
contract DepositLiquidityVault is OfferConfiguration {
    function run(string memory offerName, uint256 amount) external {
        Environment memory env = _loadEnvironment();
        Configuration memory config = _loadOfferConfiguration();
        _init(env.diamond, env.safe);
        require(amount > 0, "Deposit amount is zero");
        OfferDefinition memory offer = _offer(config, offerName);
        // A buy's source holds the managed token, which this script does not deposit.
        require(
            !_is(_assetVault(offer), "none"),
            offer.direction == OfferDirection.ManagedToAsset
                ? "Offer has no source vault"
                : "Buy offer has no destination vault; stock a source vault with depositConfigurableVault"
        );
        bytes32 vaultId = _liquidityVaultId(config, _assetVault(offer));
        IDiamondProxy app = IDiamondProxy(diamond);
        OfferConfig memory live = app.getOfferConfig(_offerId(offer));
        require(
            (offer.direction == OfferDirection.ManagedToAsset ? live.sourceVaultId : live.destinationVaultId)
                == vaultId,
            "Live offer liquidity vault differs from config"
        );
        require(
            app.getConfigurableVault(vaultId).kind == ConfigurableVaultKind.Liquidity,
            "Live vault must be liquidity kind"
        );
        uint256 balanceBefore = app.configurableVaultBalance(vaultId, offer.assetToken);
        require(IERC20(offer.assetToken).balanceOf(safe) >= amount, "Safe asset balance below deposit amount");
        _ensureApproval(offer.assetToken, amount);
        _depositConfigurableVault(vaultId, offer.assetToken, amount);
        require(
            app.configurableVaultBalance(vaultId, offer.assetToken) == balanceBefore + amount,
            "Unexpected vault balance after deposit"
        );
        _log("Deposit asset", offer.assetToken);
        _log("Liquidity vault", vaultId);
        _log("Deposit amount", amount);
        _printTxs();
    }
}
