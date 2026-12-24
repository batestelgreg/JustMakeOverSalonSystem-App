using System;
using System.Collections.Generic;

namespace JustMakeOverSalonApp.Inventory.Models
{
    // Kani nga model kay para sa item nga may live stock balance.
    public sealed class InventoryItemRecord
    {
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public int CategoryID { get; set; }
        public string CategoryName { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
        public int ReorderPoint { get; set; }
        public decimal UnitPrice { get; set; }
        public bool IsActive { get; set; }
        public int QuantityOnHand { get; set; }
        public int QuantityReserved { get; set; }
        public int QuantityAvailable { get; set; }
        public bool IsLowStock { get; set; }
    }

    // Kani nga model kay para sa category dropdown ug settings list.
    public sealed class CategoryRecord
    {
        public int CategoryID { get; set; }
        public string CategoryName { get; set; }
        public bool IsActive { get; set; }
        public int ItemCount { get; set; }
    }

    // Kani nga model kay para sa stock movement logs.
    public sealed class InventoryLogRecord
    {
        public long LogID { get; set; }
        public string ItemName { get; set; }
        public string ItemCode { get; set; }
        public string TransactionType { get; set; }
        public int QuantityChange { get; set; }
        public int PreviousQuantity { get; set; }
        public int NewQuantity { get; set; }
        public string ReferenceType { get; set; }
        public string Remarks { get; set; }
        public DateTime TransactionDate { get; set; }
        public string UserName { get; set; }

        // Kani nga duha kay computed sa usp_Inventory_GetLogs para sa display:
        // Reference = RF-/RefP-/RR-/ADJ- format; Source = flowchart stage.
        public string Reference { get; set; }
        public string Source { get; set; }
    }

    // Kani nga model kay para sa mga active reservations.
    public sealed class ReservationRecord
    {
        public int ReservationID { get; set; }
        public int RequisitionID { get; set; }
        public string ItemName { get; set; }
        public string ItemCode { get; set; }
        public int QuantityReserved { get; set; }
        public DateTime ReservationDate { get; set; }
        public string Status { get; set; }
        public string RequestorName { get; set; }
    }

    // Kani nga model kay para sa replenishment requests (RepF).
    public sealed class RepFRecord
    {
        public int RepFID { get; set; }
        public int ItemID { get; set; }
        public string ItemName { get; set; }
        public string ItemCode { get; set; }
        public int QuantityNeeded { get; set; }
        public DateTime DateGenerated { get; set; }
        public string Status { get; set; }

        // Kani nga field kay para sa trace: ang requisition nga
        // nag-generate sa shortage (Requisition # sa RepF table).
        public int? OriginRequisitionID { get; set; }
    }

    // Kani nga model kay para sa result sa issuance (flowchart Figure 8.A).
    public sealed class IssueOutcome
    {
        public string Outcome { get; set; }
        public int ReservedQuantity { get; set; }
        public int ShortageQuantity { get; set; }
        public int? RepFID { get; set; }
    }

    // Kani nga model kay para sa result sa item creation (generated code).
    public sealed class CreateItemResult
    {
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
    }

    // Kani nga model kay para sa dashboard inventory panel summary.
    public sealed class InventoryPanelSummary
    {
        public int TotalItems { get; set; }
        public int LowStockItems { get; set; }
        public int ReservedUnits { get; set; }
        public int PendingRepFs { get; set; }
        public int PartialReservations { get; set; }
        public int RecentMovements { get; set; }
    }

    // Kani nga model kay para sa usa ka item breakdown sulod sa requisition sa Inventory view.
    public sealed class InventoryRequisitionItemRecord
    {
        public int RequisitionID { get; set; }
        public int RequisitionDetailID { get; set; }
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
        public int QuantityRequested { get; set; }
        public int? QuantityApproved { get; set; }
        public int QuantityReserved { get; set; }
        public int QuantityDelivered { get; set; }
        public int QuantityShortage { get; set; }
        public string DetailStatus { get; set; }
        public int? RepFID { get; set; }
        public string RepFStatus { get; set; }
        public int? POID { get; set; }
        public string POStatus { get; set; }
        public DateTime? ExpectedDeliveryDate { get; set; }
    }

    // Kani nga model kay para sa requisition visibility card sulod sa Inventory page.
    public sealed class InventoryRequisitionRecord
    {
        public int RequisitionID { get; set; }
        public string RFCode { get; set; }
        public string RequestorName { get; set; }
        public string RequestorRole { get; set; }
        public string ApproverName { get; set; }
        public DateTime RequestDate { get; set; }
        public DateTime RequiredDate { get; set; }
        public DateTime? ApprovedDate { get; set; }
        public string Status { get; set; }
        public string FulfillmentState { get; set; }
        public string Justification { get; set; }
        public string RejectionReason { get; set; }
        public int TotalRequested { get; set; }
        public int TotalApproved { get; set; }
        public int TotalReserved { get; set; }
        public int TotalDelivered { get; set; }
        public int TotalShortage { get; set; }
        public DateTime? NextExpectedDeliveryDate { get; set; }
        public string ItemsSummary { get; set; }
        public IList<InventoryRequisitionItemRecord> Items { get; set; } = new List<InventoryRequisitionItemRecord>();
    }

    // Kani nga model kay nagdala sa tanang page data sa usa ka database call
    // aron dili lima ka connections matag pag-load sa Inventory page.
    public sealed class InventoryOverview
    {
        public IList<InventoryItemRecord> Items { get; set; }
        public IList<CategoryRecord> Categories { get; set; }
        public IList<ReservationRecord> Reservations { get; set; }
        public IList<RepFRecord> RepFs { get; set; }
        public IList<InventoryLogRecord> Logs { get; set; }
        public IList<InventoryRequisitionRecord> Requisitions { get; set; }
    }
}
