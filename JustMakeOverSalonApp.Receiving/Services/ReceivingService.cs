using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Globalization;
using System.Threading;
using System.Threading.Tasks;
using JustMakeOverSalonApp.Core.Contracts;
using JustMakeOverSalonApp.Core.Data;
using JustMakeOverSalonApp.Core.Models;
using JustMakeOverSalonApp.Core.Services;
using JustMakeOverSalonApp.Core.Validation;
using JustMakeOverSalonApp.Receiving.Repositories;

namespace JustMakeOverSalonApp.Receiving.Services
{
    // Kani nga service kay nagdala sa business rules sa Receiving module.
    // Tanang operations moagi dinhi para sa validation ug permission checks.
    public sealed class ReceivingService
    {
        private readonly Repositories.ReceivingRepository repository;

        public ReceivingService(Repositories.ReceivingRepository repository)
        {
            this.repository = repository ??
                throw new ArgumentNullException(nameof(repository));
        }

        // Kani nga method nagkuha sa TANANG page data sa usa ra ka call
        // (pending queue + receiving history).
        public Task<Models.ReceivingOverview> LoadOverviewAsync(CurrentUser actor)
        {
            actor.RequirePermission(PermissionCodes.ReceivingView);
            return Task.FromResult(repository.LoadOverview(actor.UserID));
        }

        // Kani nga method nag-submit sa receiving (flowchart Figure 8.B):
        // record sa receipt + increase sa stock + allocation sa mga naghuwat
        // nga reservations. Ang tinuod nga transaction kay sa shared engine
        // (usp_Inventory_ReceiveStock) mao nga usa ra ang receiving flow.
        public Task SubmitAsync(
            CurrentUser actor,
            int itemID,
            int quantityReceived,
            int? repFID,
            string remarks,
            string signatureImage,
            bool confirmed)
        {
            actor.RequirePermission(PermissionCodes.ReceivingManage);

            if (itemID <= 0)
            {
                throw new BusinessException("A valid item is required.");
            }

            if (quantityReceived <= 0)
            {
                throw new BusinessException(
                    "The received quantity must be greater than zero.");
            }

            if (!confirmed)
            {
                throw new BusinessException(
                    "Please confirm your signature before recording the receipt.");
            }

            DocumentSignatureService.ValidateSignatureImage(
                signatureImage,
                "A signature is required to record the receiving report.");

            repository.SubmitReceive(
                actor.UserID,
                itemID,
                quantityReceived,
                repFID.HasValue && repFID.Value > 0 ? repFID : null,
                remarks,
                signatureImage,
                true);

            return Task.CompletedTask;
        }

        // Kani nga method nag-receive sa checked DR gikan sa Purchasing.
        public Task ReceiveCheckedDRAsync(
            CurrentUser actor,
            int drID,
            string signatureImage,
            bool confirmed)
        {
            actor.RequirePermission(PermissionCodes.ReceivingManage);

            if (drID <= 0)
            {
                throw new BusinessException("A valid delivery receipt is required.");
            }

            if (!confirmed)
            {
                throw new BusinessException(
                    "Please confirm your signature before receiving the checked delivery.");
            }

            DocumentSignatureService.ValidateSignatureImage(
                signatureImage,
                "A signature is required to receive a checked delivery.");

            repository.ReceiveCheckedDR(actor.UserID, drID, signatureImage, true);

            return Task.CompletedTask;
        }

        // Kani nga method nagkuha sa real Receiving Report print data
        // on-demand. Dili ni mo-apil sa page load.
        public Task<Dictionary<string, object>> GetPrintAsync(
            CurrentUser actor,
            long inventoryLogID)
        {
            actor.RequirePermission(PermissionCodes.ReceivingView);

            if (inventoryLogID <= 0)
            {
                throw new BusinessException(
                    "A valid receiving record is required.");
            }

            var receipt = repository.GetPrint(
                actor.UserID,
                inventoryLogID);

            if (receipt == null)
            {
                throw new BusinessException(
                    "The receiving record could not be found.");
            }

            return Task.FromResult(receipt);
        }

        public Task<Dictionary<string, object>> RecordDRAsync(
            CurrentUser actor,
            string payloadJson,
            string signatureImage,
            bool confirmed)
        {
            actor.RequirePermission(PermissionCodes.ReceivingManage);

            if (!confirmed)
            {
                throw new BusinessException("Please confirm your signature before recording the supplier delivery check.");
            }

            DocumentSignatureService.ValidateSignatureImage(
                signatureImage,
                "A signature is required to record the supplier delivery check.");

            try
            {
                return Task.FromResult(repository.ExecuteWorkspaceAction(actor.UserID, "RecordDR", payloadJson));
            }
            catch (SqlException ex) when (ex.Number >= 50000)
            {
                throw new BusinessException(ex.Message);
            }
        }

        public Task<Dictionary<string, object>> MarkReplacementSentAsync(CurrentUser actor, int drID)
        {
            actor.RequirePermission(PermissionCodes.ReceivingManage);

            if (drID <= 0)
            {
                throw new BusinessException("A valid delivery receipt is required.");
            }

            try
            {
                return Task.FromResult(repository.ExecuteWorkspaceAction(
                    actor.UserID,
                    "ReplacementSent",
                    string.Format(CultureInfo.InvariantCulture, "{{\"drID\":{0}}}", drID)));
            }
            catch (SqlException ex) when (ex.Number >= 50000)
            {
                throw new BusinessException(ex.Message);
            }
        }

        public Task<Dictionary<string, object>> GetReturnSlipPrintAsync(CurrentUser actor, int drID)
        {
            actor.RequirePermission(PermissionCodes.ReceivingView);

            if (drID <= 0)
            {
                throw new BusinessException("A valid delivery receipt is required.");
            }

            try
            {
                var slip = repository.GetReturnSlipPrint(actor.UserID, drID);
                if (slip == null)
                {
                    throw new BusinessException("The delivery receipt could not be found.");
                }

                return Task.FromResult(slip);
            }
            catch (SqlException ex) when (ex.Number >= 50000)
            {
                throw new BusinessException(ex.Message);
            }
        }

        public async Task<Dictionary<string, object>> SendReplacementEmailAsync(
            CurrentUser actor,
            int poID,
            int drID,
            int replacementQty,
            string deliveryReference,
            string customSubject,
            string customBody,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            actor.RequirePermission(PermissionCodes.ReceivingManage);

            if (poID <= 0)
            {
                throw new BusinessException("A valid purchase order is required.");
            }

            if (string.IsNullOrWhiteSpace(customBody))
            {
                throw new BusinessException("Please enter the replacement message before sending.");
            }

            var order = repository.GetPurchaseOrderPrint(actor.UserID, poID);
            if (order == null)
            {
                throw new BusinessException("The related purchase order could not be found.");
            }

            string poCode = DocumentCodeFormatter.FormatPurchaseOrder(poID);
            string salonName = ReadString(order, "SalonName", EmailSettingsRepository.DefaultSenderName);
            string salonTagline = ReadString(order, "SalonTagline", "Beauty Salon & Spa");
            string itemName = ReadString(order, "ItemName", string.Empty);
            string supplierName = ReadString(order, "SupplierName", "Supplier");
            string recipientRaw = ReadString(order, "SupplierEmail", string.Empty).Trim();

            if (!EmailSettingsRepository.IsValidEmailFormat(recipientRaw))
            {
                throw new BusinessException(
                    string.IsNullOrWhiteSpace(recipientRaw)
                        ? "This supplier has no email address on file. Update the supplier record under Suppliers first."
                        : "The supplier email address (\"" + recipientRaw + "\") is not valid. Please update it under Suppliers.");
            }

            var settingsRepo = new EmailSettingsRepository(new SqlConnectionFactory());
            SmtpRuntimeConfig config = settingsRepo.ResolveRuntimeConfig(actor.UserID, salonName);

            string subject = string.IsNullOrWhiteSpace(customSubject)
                ? string.Format(CultureInfo.InvariantCulture, "Replacement Request: {0} — {1}", poCode, salonName)
                : customSubject.Trim();
            if (subject.Length > 250)
            {
                subject = subject.Substring(0, 250);
            }

            long emailLogID;
            try
            {
                var pending = repository.BeginReplacementEmailLog(actor.UserID, poID, subject);
                emailLogID = Convert.ToInt64(pending["EmailLogID"], CultureInfo.InvariantCulture);
            }
            catch (SqlException sqlEx) when (sqlEx.Number >= 50000)
            {
                throw new BusinessException(sqlEx.Message);
            }

            string refCode = string.IsNullOrWhiteSpace(deliveryReference)
                ? "DR-" + drID.ToString("D4", CultureInfo.InvariantCulture)
                : deliveryReference.Trim();

            try
            {
                string htmlBody = EmailSettingsRepository.BuildReplacementEmailHtml(
                    salonName,
                    salonTagline,
                    config.LogoUrl,
                    poCode,
                    refCode,
                    itemName,
                    replacementQty,
                    customBody.Trim());

                await EmailSettingsRepository.DispatchEmailAsync(
                    config,
                    recipientRaw,
                    supplierName,
                    subject,
                    htmlBody,
                    customBody.Trim(),
                    cancellationToken).ConfigureAwait(false);

                var completed = repository.CompleteReplacementEmailLog(actor.UserID, emailLogID, "Sent", null);

                if (drID > 0)
                {
                    try
                    {
                        repository.ExecuteWorkspaceAction(
                            actor.UserID,
                            "ReplacementSent",
                            string.Format(CultureInfo.InvariantCulture, "{{\"drID\":{0}}}", drID));
                    }
                    catch
                    {
                        // Ignore if already recorded.
                    }
                }

                completed["Message"] = string.Format(
                    CultureInfo.InvariantCulture,
                    "Replacement request for {0} was emailed to {1} from {2}.",
                    poCode,
                    recipientRaw,
                    config.SenderEmail);

                return completed;
            }
            catch (Exception ex)
            {
                try
                {
                    repository.CompleteReplacementEmailLog(actor.UserID, emailLogID, "Failed", ex.Message);
                }
                catch
                {
                    // Swallow logging errors so original error reaches caller.
                }

                throw new BusinessException(ex.Message);
            }
        }

        private static string ReadString(Dictionary<string, object> row, string key, string fallback)
        {
            if (row != null && row.TryGetValue(key, out object value) && value != null)
            {
                string text = Convert.ToString(value, CultureInfo.InvariantCulture);
                if (!string.IsNullOrWhiteSpace(text))
                {
                    return text.Trim();
                }
            }

            return fallback;
        }
    }
}
