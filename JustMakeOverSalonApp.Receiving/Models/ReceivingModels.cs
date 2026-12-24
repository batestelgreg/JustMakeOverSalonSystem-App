using System;
using System.Collections.Generic;

namespace JustMakeOverSalonApp.Receiving.Models
{
    // Kani nga model kay para sa usa ka pending nga RepF sa receiving queue.
    public sealed class ReceivingPendingRecord
    {
        public int RepFID { get; set; }
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
        public int QuantityNeeded { get; set; }
        public DateTime DateGenerated { get; set; }

        // Kani nga duha kay stock context para makita sa clerk kung
        // igo na ba ang stock bisan wala pa madawatan ang RepF.
        public int QuantityOnHand { get; set; }
        public int QuantityAvailable { get; set; }

        // Kani nga field kay para sa partial receive tracking: ang
        // remaining needed = QuantityNeeded - QuantityReceived.
        public int QuantityReceived { get; set; }
    }

    // Kani nga model kay para sa usa ka narecord na nga receipt sa history.
    public sealed class ReceivingHistoryRecord
    {
        public long LogID { get; set; }
        public DateTime TransactionDate { get; set; }
        public string ItemName { get; set; }
        public string ItemCode { get; set; }
        public int QuantityChange { get; set; }
        public int PreviousQuantity { get; set; }
        public int NewQuantity { get; set; }
        public string Remarks { get; set; }
        public string UserName { get; set; }

        // Kani nga duha kay computed sa usp_Receiving_GetHistory:
        // Reference = RR-#### o RefP-#### (tinuod nga record, walay fake);
        // Source = Replenishment kung RepF, Manual receipt kung wala.
        public string Reference { get; set; }
        public string Source { get; set; }
    }

    // Kani nga model kay para sa item dropdown sa manual receiving
    // ("Receive without reference").
    public sealed class ReceivingItemRecord
    {
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
        public int QuantityOnHand { get; set; }
        public int QuantityAvailable { get; set; }
    }

    // Kani nga model kay para sa checked DR nga naghulat pa nga
    // ma-receive sa receiving clerk (gikan sa Purchasing workspace).
    // QuantityAccepted ang tinuod nga nadawat gikan sa supplier.
    public sealed class ReceivingCheckedDRRecord
    {
        public int DRID { get; set; }
        public int POID { get; set; }
        public string SupplierDRNumber { get; set; }
        public int RepFID { get; set; }
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public int QuantityAccepted { get; set; }
        public DateTime DeliveryDate { get; set; }
        public string Notes { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
    }

    // Dispatched PO eligible for supplier delivery inspection in Receiving.
    public sealed class ReceivingDispatchedPORecord
    {
        public int POID { get; set; }
        public int PRID { get; set; }
        public int RepFID { get; set; }
        public int? OriginRequisitionID { get; set; }
        public string OriginRFCode { get; set; }
        public int ItemID { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public int SupplierID { get; set; }
        public string SupplierName { get; set; }
        public string SupplierEmail { get; set; }
        public int QuantityOrdered { get; set; }
        public int AcceptedQuantity { get; set; }
        public int StockedQuantity { get; set; }
        public int OutstandingQuantity { get; set; }
        public string Status { get; set; }
        public DateTime? ExpectedDate { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
    }

    // Supplier delivery check / DR inspection history row.
    public sealed class ReceivingDeliveryCheckRecord
    {
        public int DRID { get; set; }
        public int POID { get; set; }
        public string SupplierDRNumber { get; set; }
        public DateTime DeliveryDate { get; set; }
        public string Status { get; set; }
        public string Notes { get; set; }
        public int QuantityDelivered { get; set; }
        public int QuantityAccepted { get; set; }
        public int QuantityRejected { get; set; }
        public int? RMID { get; set; }
        public bool InventoryUpdated { get; set; }
        public DateTime? ReplacementRequestedAt { get; set; }
        public string ItemCode { get; set; }
        public string ItemName { get; set; }
        public string SupplierName { get; set; }
        public string SupplierEmail { get; set; }
        public int POOutstandingQuantity { get; set; }
        public string POStatus { get; set; }
        public string UnitOfMeasure { get; set; }
        public string ContentSize { get; set; }
        public DateTime? ExpirationDate { get; set; }
    }

    // Kani nga model kay nagdala sa TANANG page data sa usa ka database call
    // (pending queue + history + items + checked DR queue + supplier delivery checks)
    // aron usa ra ka connection ang gamiton.
    public sealed class ReceivingOverview
    {
        public IList<ReceivingPendingRecord> Pending { get; set; }
        public IList<ReceivingHistoryRecord> History { get; set; }
        public IList<ReceivingItemRecord> Items { get; set; }
        public IList<ReceivingCheckedDRRecord> CheckedDRs { get; set; }
        public IList<ReceivingDispatchedPORecord> DispatchedPOs { get; set; }
        public IList<ReceivingDeliveryCheckRecord> DeliveryChecks { get; set; }
    }
}
