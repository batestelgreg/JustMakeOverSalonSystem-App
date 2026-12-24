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

        public static string FormatUnitWithContent(string unitOfMeasure, string contentSize)
        {
            string uom = (unitOfMeasure ?? string.Empty).Trim();
            string content = (contentSize ?? string.Empty).Trim();

            if (string.IsNullOrEmpty(uom))
            {
                return content;
            }

            if (string.IsNullOrEmpty(content))
            {
                return uom;
            }

            return uom + " (" + content + ")";
        }
    }
}
