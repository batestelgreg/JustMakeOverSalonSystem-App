using System.Globalization;

namespace JustMakeOverSalonApp.Core.Contracts
{
    /// <summary>
    /// Shared canonical formatter for business document codes (e.g. RF-0098, PO-0012).
    /// </summary>
    public static class DocumentCodeFormatter
    {
        public static string FormatRequisition(int requisitionID)
        {
            return requisitionID > 0
                ? "RF-" + requisitionID.ToString("D4", CultureInfo.InvariantCulture)
                : string.Empty;
        }

        public static string FormatPurchaseOrder(int poID)
        {
            return poID > 0
                ? "PO-" + poID.ToString("D4", CultureInfo.InvariantCulture)
                : string.Empty;
        }
    }
}
