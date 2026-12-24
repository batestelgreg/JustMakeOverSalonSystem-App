using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using JustMakeOverSalonApp.Core.Bridge;
using JustMakeOverSalonApp.Core.Data;

namespace JustMakeOverSalonApp.Receiving.Operations
{
    // Kani nga class kay nag-register sa tanang bridge operations sa Receiving module.
    // Kini nga file kay iya ra sa Receiving developer - dili na mo-touch sa FrontendBridge.cs.
    public sealed class ReceivingModule : IModuleOperations
    {
        private IOperationContext context;
        private Services.ReceivingService service;

        public void RegisterOperations(OperationRegistry registry, IOperationContext context)
        {
            // Kani nga context ug service kay gigamit sa tanang handlers sa module.
            this.context = context;
            this.service = new Services.ReceivingService(
                new Repositories.ReceivingRepository(new SqlConnectionFactory()));

            // Kani mga operation names kay ang bridge contract sa Receiving page.
            registry.Register("ReceivingOverview", HandleReceivingOverviewAsync);
            registry.Register("ReceivingSubmit", HandleReceivingSubmitAsync);
            registry.Register("ReceivingCheckedDR", HandleReceivingCheckedDRAsync);
            registry.Register("ReceivingRecordDR", HandleReceivingRecordDRAsync);
            registry.Register("ReceivingReplacementSent", HandleReceivingReplacementSentAsync);
            registry.Register("ReceivingReturnSlipPrint", HandleReceivingReturnSlipPrintAsync);
            registry.Register("ReceivingSendReplacementEmail", HandleReceivingSendReplacementEmailAsync);

            // Kani nga operation kay ON-DEMAND print call ra. Wala ni
            // ma-apil sa page load.
            registry.Register("ReceivingPrint", HandleReceivingPrintAsync);
        }

        // Kani nga handler nagdala sa TANANG page data sa usa ra ka response
        // (pending queue + history) aron usa ra ka bridge call ang page load.
        private async Task HandleReceivingOverviewAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            var overview = await service.LoadOverviewAsync(actor);

            // Kani nga wrap kay para lowercase ang JSON keys (walay camelCase
            // ang JavaScriptSerializer, maong ano-on ang names diri).
            context.SendResponse(requestID, true, new
            {
                pending = overview.Pending,
                history = overview.History,
                items = overview.Items,
                checkedDRs = overview.CheckedDRs,
                dispatchedPOs = overview.DispatchedPOs,
                deliveryChecks = overview.DeliveryChecks
            }, null);
        }

        // Kani nga handler nag-submit sa usa ka receipt uban sa digital signature.
        private async Task HandleReceivingSubmitAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            string confirmedText = context.GetValueAsString(payload, "confirmed");
            bool confirmed = string.Equals(confirmedText, "true", System.StringComparison.OrdinalIgnoreCase)
                || confirmedText == "1";

            await service.SubmitAsync(
                actor,
                context.GetValueAsInt(payload, "itemID"),
                context.GetValueAsInt(payload, "quantityReceived"),
                ParseOptionalID(context.GetValueAsString(payload, "repFID")),
                context.GetValueAsString(payload, "remarks"),
                context.GetValueAsString(payload, "signature"),
                confirmed);

            context.SendResponse(requestID, true, null, null);
        }

        // Kani nga handler nag-receive sa checked DR gikan sa Purchasing uban sa signature.
        private async Task HandleReceivingCheckedDRAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            string confirmedText = context.GetValueAsString(payload, "confirmed");
            bool confirmed = string.Equals(confirmedText, "true", System.StringComparison.OrdinalIgnoreCase)
                || confirmedText == "1";

            await service.ReceiveCheckedDRAsync(
                actor,
                context.GetValueAsInt(payload, "drid"),
                context.GetValueAsString(payload, "signature"),
                confirmed);

            context.SendResponse(requestID, true, null, null);
        }

        // Kani nga handler nagkuha sa real Receiving Report print data
        // (header + supplier/RepF context) on-demand.
        private async Task HandleReceivingPrintAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();

            long.TryParse(
                context.GetValueAsString(payload, "inventoryLogID"),
                out long inventoryLogID);

            var receipt = await service.GetPrintAsync(
                actor,
                inventoryLogID);

            context.SendResponse(requestID, true, new { receipt }, null);
        }

        private async Task HandleReceivingRecordDRAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            string signature = context.GetValueAsString(payload, "signature");
            string confirmedText = context.GetValueAsString(payload, "confirmed");
            bool confirmed = string.Equals(confirmedText, "true", StringComparison.OrdinalIgnoreCase)
                || confirmedText == "1";

            var cleanPayload = new Dictionary<string, object>(payload);
            cleanPayload.Remove("signature");
            cleanPayload.Remove("confirmed");

            string json = new JavaScriptSerializer().Serialize(cleanPayload);
            var result = await service.RecordDRAsync(actor, json, signature, confirmed);

            if (result != null && result.TryGetValue("ID", out object idObj) && idObj != null
                && int.TryParse(Convert.ToString(idObj), out int drID) && drID > 0)
            {
                var sigRepo = new DocumentSignatureRepository(new SqlConnectionFactory());
                sigRepo.Sign(actor.UserID, "DELIVERY_CHECK", drID, "Checked", signature, true);
            }

            context.SendResponse(requestID, true, result, null);
        }

        private async Task HandleReceivingReplacementSentAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            int drID = context.GetValueAsInt(payload, "drID");
            var result = await service.MarkReplacementSentAsync(actor, drID);
            context.SendResponse(requestID, true, result, null);
        }

        private async Task HandleReceivingReturnSlipPrintAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            int drID = context.GetValueAsInt(payload, "drID");
            var slip = await service.GetReturnSlipPrintAsync(actor, drID);
            context.SendResponse(requestID, true, new { slip }, null);
        }

        private async Task HandleReceivingSendReplacementEmailAsync(Dictionary<string, object> payload, string requestID)
        {
            var actor = context.RequireUser();
            var result = await service.SendReplacementEmailAsync(
                actor,
                context.GetValueAsInt(payload, "poID"),
                context.GetValueAsInt(payload, "drID"),
                context.GetValueAsInt(payload, "replacementQty"),
                context.GetValueAsString(payload, "deliveryReference"),
                context.GetValueAsString(payload, "subject"),
                context.GetValueAsString(payload, "body"));

            context.SendResponse(requestID, true, result, null);
        }

        // Kani nga helper kay mo-convert sa repFID string ngadto sa nullable int
        // (empty o 0 = walay RepF nga gi-receivean).
        private static int? ParseOptionalID(string value)
        {
            if (string.IsNullOrWhiteSpace(value) || !int.TryParse(value, out int parsed) || parsed <= 0)
            {
                return null;
            }

            return parsed;
        }
    }
}
