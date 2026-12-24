USE JustMakeOverSalonDB;
GO

SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/* =====================================================================
   V044: Inventory Content/Size & Expiration Date, Requested Requisitions
         Newest-First Ordering, and Consistent Unit+Content Reflection
   ===================================================================== */

IF COL_LENGTH(N'dbo.ITEMS', N'ContentSize') IS NULL
BEGIN
    ALTER TABLE [dbo].[ITEMS]
        ADD [ContentSize] [nvarchar](40) NULL;
END;
GO

IF COL_LENGTH(N'dbo.ITEMS', N'ExpirationDate') IS NULL
BEGIN
    ALTER TABLE [dbo].[ITEMS]
        ADD [ExpirationDate] [date] NULL;
END;
GO

/* Normalize existing ItemName values that previously embedded unit/volume suffixes. */
UPDATE dbo.ITEMS
SET
    ItemName = N'Shampoo',
    ContentSize = N'1000 ml'
WHERE ContentSize IS NULL
  AND LTRIM(RTRIM(ItemName)) = N'Shampoo (Salon Size)';

UPDATE dbo.ITEMS
SET
    ItemName = N'Disposable Gloves',
    ContentSize = N'1 pair'
WHERE ContentSize IS NULL
  AND LTRIM(RTRIM(ItemName)) = N'Disposable Gloves (Pair)';

UPDATE dbo.ITEMS
SET
    ItemName = N'Keratin Hair Treatment',
    ContentSize = N'1000 ml'
WHERE ContentSize IS NULL
  AND LTRIM(RTRIM(ItemName)) = N'Keratin Hair Treatment (1000ml)';

UPDATE dbo.ITEMS
SET
    ItemName = N'Oxidizing Cream Developer 9%',
    ContentSize = N'1000 ml'
WHERE ContentSize IS NULL
  AND LTRIM(RTRIM(ItemName)) = N'Oxidizing Cream Developer 9% (1000ml)';

UPDATE dbo.ITEMS
SET
    ItemName = N'Sulfate-Free Keratin Shampoo',
    ContentSize = N'1 L'
WHERE ContentSize IS NULL
  AND LTRIM(RTRIM(ItemName)) = N'Sulfate-Free Keratin Shampoo (1L)';
GO

CREATE OR ALTER FUNCTION [dbo].[fn_FormatUnitWithContent]
(
    @UnitOfMeasure NVARCHAR(40),
    @ContentSize NVARCHAR(40)
)
RETURNS NVARCHAR(90)
WITH SCHEMABINDING
AS
BEGIN
    DECLARE @uom NVARCHAR(40) = NULLIF(LTRIM(RTRIM(@UnitOfMeasure)), N'');
    DECLARE @size NVARCHAR(40) = NULLIF(LTRIM(RTRIM(@ContentSize)), N'');

    IF @uom IS NULL
        RETURN @size;

    IF @size IS NULL
        RETURN @uom;

    RETURN CONCAT(@uom, N' (', @size, N')');
END;
GO

CREATE OR ALTER VIEW [dbo].[vw_PurchasingWorkspacePO]
AS
SELECT
    po.POID,
    po.PRID,
    po.SupplierID,
    s.SupplierName,
    s.Email AS SupplierEmail,
    rr.RepFID,
    rr.OriginRequisitionID,
    rr.ItemID,
    i.ItemCode,
    i.ItemName,
    po.QuantityOrdered,
    po.UnitPrice,
    po.TotalAmount,
    po.Status,
    po.DateIssued,
    YEAR(po.DateIssued) AS BudgetYear,
    t.ExpectedDate,
    t.DispatchedAt,
    t.DecisionReason,
    ISNULL(t.ReceivedBeforeOrder, 0) AS ReceivedBeforeOrder,
    rr.QuantityReceived AS RepFQuantityReceived,
    ISNULL(a.AcceptedQuantity, 0) AS AcceptedQuantity,
    po.QuantityOrdered - ISNULL(a.AcceptedQuantity, 0)
        AS OutstandingQuantity,
    ISNULL(m.StockedQuantity, 0) AS StockedQuantity,
    em.EmailStatus,
    em.SentAt AS EmailSentAt,
    em.RecipientEmail AS EmailRecipient,
    em.ErrorMessage AS EmailErrorMessage,
    i.UnitOfMeasure,
    i.ContentSize,
    i.ExpirationDate
FROM dbo.PURCHASE_ORDERS po
INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
INNER JOIN dbo.ITEMS i ON i.ItemID = rr.ItemID
INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
LEFT JOIN dbo.PURCHASING_PO_TRACKING t ON t.POID = po.POID
OUTER APPLY
(
    SELECT SUM(drd.QuantityAccepted) AS AcceptedQuantity
    FROM dbo.DELIVERY_RECEIPTS dr
    INNER JOIN dbo.DELIVERY_RECEIPT_DETAILS drd ON drd.DRID = dr.DRID
    WHERE dr.POID = po.POID
) a
OUTER APPLY
(
    SELECT SUM(rmd.QuantityReceived) AS StockedQuantity
    FROM dbo.DELIVERY_RECEIPTS dr
    INNER JOIN dbo.RECEIVING_MEMOS rm ON rm.DRID = dr.DRID
    INNER JOIN dbo.RECEIVING_MEMO_DETAILS rmd ON rmd.RMID = rm.RMID
    WHERE dr.POID = po.POID
      AND rm.InventoryUpdated = 1
) m
OUTER APPLY
(
    SELECT TOP (1)
        el.EmailStatus,
        el.SentAt,
        el.RecipientEmail,
        el.ErrorMessage
    FROM dbo.EMAIL_LOGS el
    WHERE el.POID = po.POID
      AND el.EmailType = 'PURCHASE_ORDER'
    ORDER BY el.EmailLogID DESC
) em;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_CreateItem]
    @ActorUserID INT,
    @ItemCode VARCHAR(30) = NULL,
    @ItemName NVARCHAR(200),
    @CategoryID INT,
    @UnitOfMeasure NVARCHAR(40),
    @ReorderPoint INT,
    @UnitPrice DECIMAL(18,2),
    @InitialQuantity INT,
    @ContentSize NVARCHAR(40) = NULL,
    @ExpirationDate DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ItemName = NULLIF(LTRIM(RTRIM(@ItemName)), N'');
    SET @UnitOfMeasure = NULLIF(LTRIM(RTRIM(@UnitOfMeasure)), N'');
    SET @ContentSize = NULLIF(LTRIM(RTRIM(@ContentSize)), N'');

    IF NULLIF(LTRIM(RTRIM(@ItemCode)), '') IS NULL
    BEGIN
        DECLARE @MaxNum INT = (
            SELECT MAX(TRY_CAST(SUBSTRING(ItemCode, 5, 10) AS INT))
            FROM ITEMS
            WHERE ItemCode LIKE 'ITM-[0-9]%'
        );

        DECLARE @Candidate VARCHAR(30) =
            'ITM-' + RIGHT('000' + CAST(ISNULL(@MaxNum, 0) + 1 AS VARCHAR(10)), 3);

        WHILE EXISTS (SELECT 1 FROM ITEMS WHERE ItemCode = @Candidate)
        BEGIN
            SET @MaxNum = ISNULL(@MaxNum, 0) + 1;
            SET @Candidate = 'ITM-' + RIGHT('000' + CAST(@MaxNum AS VARCHAR(10)), 3);
        END;

        SET @ItemCode = @Candidate;
    END;

    IF @ItemName IS NULL OR @UnitOfMeasure IS NULL
        THROW 50302, 'Item name and unit of measure are required.', 1;

    IF @ReorderPoint < 0 OR @UnitPrice < 0 OR @InitialQuantity < 0
        THROW 50303, 'Reorder point, unit price, and quantity cannot be negative.', 1;

    IF NOT EXISTS (
        SELECT 1
        FROM USERS u
        INNER JOIN ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'inventory.create'
    )
        THROW 50304, 'You do not have permission to create inventory items.', 1;

    IF NOT EXISTS (SELECT 1 FROM CATEGORIES WHERE CategoryID = @CategoryID)
        THROW 50305, 'The selected category is not valid.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM UNIT_OF_MEASURES
        WHERE UomName = @UnitOfMeasure COLLATE DATABASE_DEFAULT AND IsActive = 1
    )
        THROW 50370, 'The unit of measure must be selected from the unit of measures list.', 1;

    IF EXISTS (SELECT 1 FROM ITEMS WHERE ItemCode = @ItemCode)
        THROW 50306, 'The item code is already used by another item.', 1;

    BEGIN TRANSACTION;

    INSERT INTO ITEMS (ItemCode, ItemName, CategoryID, UnitOfMeasure, ReorderPoint, UnitPrice, IsActive, ContentSize, ExpirationDate)
    VALUES (@ItemCode, @ItemName, @CategoryID, @UnitOfMeasure, @ReorderPoint, @UnitPrice, 1, @ContentSize, @ExpirationDate);

    DECLARE @NewItemID INT = SCOPE_IDENTITY();

    INSERT INTO INVENTORY (ItemID, QuantityOnHand, QuantityReserved)
    VALUES (@NewItemID, @InitialQuantity, 0);

    INSERT INTO INVENTORY_LOGS (ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity, ReferenceType, Remarks, TransactionDate)
    VALUES (@NewItemID, @ActorUserID, 'Stock In', @InitialQuantity, 0, @InitialQuantity, 'INITIAL',
            N'Initial inventory setup.', SYSDATETIME());

    INSERT INTO USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
    VALUES (@ActorUserID, @ActorUserID, 'INVENTORY_ITEM_CREATED',
            CONCAT('Item ', @ItemCode, ' created with initial stock ', @InitialQuantity, '.'));

    COMMIT TRANSACTION;

    SELECT @NewItemID AS ItemID, @ItemCode AS ItemCode;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_UpdateItem]
    @ActorUserID INT,
    @ItemID INT,
    @ItemCode VARCHAR(30),
    @ItemName NVARCHAR(200),
    @CategoryID INT,
    @UnitOfMeasure NVARCHAR(40),
    @ReorderPoint INT,
    @UnitPrice DECIMAL(18,2),
    @IsActive BIT,
    @ContentSize NVARCHAR(40) = NULL,
    @ExpirationDate DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ItemCode = NULLIF(LTRIM(RTRIM(@ItemCode)), '');
    SET @ItemName = NULLIF(LTRIM(RTRIM(@ItemName)), N'');
    SET @UnitOfMeasure = NULLIF(LTRIM(RTRIM(@UnitOfMeasure)), N'');
    SET @ContentSize = NULLIF(LTRIM(RTRIM(@ContentSize)), N'');

    IF @ItemCode IS NULL OR @ItemName IS NULL OR @UnitOfMeasure IS NULL
        THROW 50307, 'Item code, name, and unit of measure are required.', 1;

    IF @ReorderPoint < 0 OR @UnitPrice < 0
        THROW 50308, 'Reorder point and unit price cannot be negative.', 1;

    IF NOT EXISTS (
        SELECT 1
        FROM USERS u
        INNER JOIN ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'inventory.update'
    )
        THROW 50309, 'You do not have permission to update inventory items.', 1;

    IF NOT EXISTS (SELECT 1 FROM ITEMS WHERE ItemID = @ItemID)
        THROW 50310, 'The item could not be found.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM UNIT_OF_MEASURES
        WHERE UomName = @UnitOfMeasure COLLATE DATABASE_DEFAULT AND IsActive = 1
    )
        THROW 50370, 'The unit of measure must be selected from the unit of measures list.', 1;

    IF EXISTS (SELECT 1 FROM ITEMS WHERE ItemCode = @ItemCode AND ItemID <> @ItemID)
        THROW 50311, 'The item code is already used by another item.', 1;

    UPDATE ITEMS
    SET ItemCode = @ItemCode,
        ItemName = @ItemName,
        CategoryID = @CategoryID,
        UnitOfMeasure = @UnitOfMeasure,
        ReorderPoint = @ReorderPoint,
        UnitPrice = @UnitPrice,
        IsActive = @IsActive,
        ContentSize = @ContentSize,
        ExpirationDate = @ExpirationDate
    WHERE ItemID = @ItemID;

    INSERT INTO USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
    VALUES (@ActorUserID, @ActorUserID, 'INVENTORY_ITEM_UPDATED',
            CONCAT('Item ', @ItemCode, ' details updated.'));
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_GetAll]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (
        SELECT 1
        FROM USERS u
        INNER JOIN ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'inventory.view'
    )
        THROW 50300, 'You do not have permission to view inventory.', 1;

    SELECT i.ItemID, i.ItemCode, i.ItemName, i.CategoryID, c.CategoryName,
           i.UnitOfMeasure, i.ReorderPoint, i.UnitPrice, i.IsActive,
           inv.QuantityOnHand, inv.QuantityReserved,
           (inv.QuantityOnHand - inv.QuantityReserved) AS QuantityAvailable,
           CAST(CASE WHEN (inv.QuantityOnHand - inv.QuantityReserved) <= i.ReorderPoint
                THEN 1 ELSE 0 END AS BIT) AS IsLowStock,
           i.ContentSize,
           i.ExpirationDate
    FROM ITEMS i
    INNER JOIN CATEGORIES c ON c.CategoryID = i.CategoryID
    INNER JOIN INVENTORY inv ON inv.ItemID = i.ItemID
    ORDER BY i.IsActive DESC, i.ItemName;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_GetRequisitions]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = N'inventory.view'
    )
        THROW 50329, 'You do not have permission to view inventory.', 1;

    ;WITH DetailProgress AS
    (
        SELECT
            rd.RequisitionDetailID,
            rd.RequisitionID,
            rd.ItemID,
            i.ItemCode,
            i.ItemName,
            i.UnitOfMeasure,
            i.ContentSize,
            i.ExpirationDate,
            rd.QuantityRequested,
            ISNULL(rd.QuantityApproved, rd.QuantityRequested) AS TargetQuantity,
            rd.QuantityApproved,
            rd.Status AS DetailStatus,
            r.Status AS RequisitionStatus,
            ISNULL(res.ActiveReserved, 0) AS QuantityReserved,
            ISNULL(del.DeliveredDone, 0) AS QuantityDelivered,
            CASE
                WHEN r.Status IN (N'Rejected', N'Cancelled')
                     OR rd.Status IN (N'Rejected', N'Cancelled')
                    THEN 0
                WHEN r.Status = N'Pending'
                    THEN 0
                WHEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                     - ISNULL(res.ActiveReserved, 0)
                     - ISNULL(del.DeliveredDone, 0) > 0
                    THEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                         - ISNULL(res.ActiveReserved, 0)
                         - ISNULL(del.DeliveredDone, 0)
                ELSE 0
            END AS QuantityShortage,
            repf.RepFID,
            repf.Status AS RepFStatus,
            repf.POID,
            repf.POStatus,
            repf.ExpectedDeliveryDate
        FROM dbo.REQUISITION_DETAILS rd
        INNER JOIN dbo.REQUISITIONS r
            ON r.RequisitionID = rd.RequisitionID
        INNER JOIN dbo.ITEMS i
            ON i.ItemID = rd.ItemID
        OUTER APPLY
        (
            SELECT SUM(ir.QuantityReserved) AS ActiveReserved
            FROM dbo.INVENTORY_RESERVATIONS ir
            WHERE ir.RequisitionDetailID = rd.RequisitionDetailID
              AND ir.Status = N'Active'
        ) res
        OUTER APPLY
        (
            SELECT SUM(di.Quantity) AS DeliveredDone
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
            WHERE d.RequisitionID = rd.RequisitionID
              AND d.Status = N'Completed'
              AND di.ItemID = rd.ItemID
        ) del
        OUTER APPLY
        (
            SELECT TOP (1)
                rr.RepFID,
                rr.Status,
                po.POID,
                po.Status AS POStatus,
                t.ExpectedDate AS ExpectedDeliveryDate
            FROM dbo.REPLENISHMENT_REQUESTS rr
            LEFT JOIN dbo.PURCHASE_REQUESTS pr ON pr.RepFID = rr.RepFID
            LEFT JOIN dbo.PURCHASE_ORDERS po
                ON (po.PRID = pr.PRID
                    OR EXISTS (SELECT 1 FROM dbo.PO_PR_Mapping m WHERE m.POID = po.POID AND m.PRID = pr.PRID))
               AND po.Status NOT IN (N'Rejected', N'Cancelled')
            LEFT JOIN dbo.PURCHASING_PO_TRACKING t ON t.POID = po.POID
            WHERE rr.OriginRequisitionID = rd.RequisitionID
              AND rr.ItemID = rd.ItemID
              AND rr.Status <> N'Cancelled'
            ORDER BY
                CASE WHEN rr.Status = N'Pending' THEN 0 ELSE 1 END,
                rr.RepFID DESC,
                po.POID DESC
        ) repf
    )
    SELECT
        r.RequisitionID,
        dbo.fn_FormatRequisitionCode(r.RequisitionID) AS RFCode,
        LTRIM(RTRIM(CONCAT(req.FirstName, N' ', req.LastName))) AS RequestorName,
        reqRole.RoleName AS RequestorRole,
        CASE
            WHEN ap.UserID IS NOT NULL
                THEN LTRIM(RTRIM(CONCAT(ap.FirstName, N' ', ap.LastName)))
            ELSE N'—'
        END AS ApproverName,
        r.RequestDate,
        r.RequiredDate,
        r.ApprovedDate,
        r.Status,
        CASE
            WHEN r.Status = N'Pending' THEN N'Pending Approval'
            WHEN r.Status = N'Rejected' THEN N'Rejected'
            WHEN r.Status = N'Cancelled' THEN N'Cancelled'
            WHEN r.Status = N'Fulfilled' THEN N'Fulfilled'
            WHEN ISNULL(agg.TotalReserved, 0) > 0 AND ISNULL(agg.TotalShortage, 0) > 0
                THEN N'Split Delivery Ready (Partial Stock)'
            WHEN ISNULL(agg.TotalReserved, 0) > 0 AND ISNULL(agg.TotalShortage, 0) = 0
                THEN N'Allocated & Ready for Delivery'
            WHEN ISNULL(agg.TotalDelivered, 0) > 0 AND ISNULL(agg.TotalShortage, 0) > 0
                THEN N'Partially Delivered (Awaiting Restock)'
            WHEN ISNULL(agg.TotalShortage, 0) > 0
                THEN N'Awaiting Procurement'
            ELSE r.Status
        END AS FulfillmentState,
        r.Justification,
        r.RejectionReason,
        ISNULL(agg.TotalRequested, 0) AS TotalRequested,
        ISNULL(agg.TotalApproved, 0) AS TotalApproved,
        ISNULL(agg.TotalReserved, 0) AS TotalReserved,
        ISNULL(agg.TotalDelivered, 0) AS TotalDelivered,
        ISNULL(agg.TotalShortage, 0) AS TotalShortage,
        agg.NextExpectedDeliveryDate,
        agg.ItemsSummary
    FROM dbo.REQUISITIONS r
    INNER JOIN dbo.USERS req ON req.UserID = r.RequestorUserID
    INNER JOIN dbo.ROLES reqRole ON reqRole.RoleID = req.RoleID
    LEFT JOIN dbo.USERS ap ON ap.UserID = r.DepartmentHeadUserID
    OUTER APPLY
    (
        SELECT
            SUM(dp.QuantityRequested) AS TotalRequested,
            SUM(ISNULL(dp.QuantityApproved, 0)) AS TotalApproved,
            SUM(dp.QuantityReserved) AS TotalReserved,
            SUM(dp.QuantityDelivered) AS TotalDelivered,
            SUM(dp.QuantityShortage) AS TotalShortage,
            MIN(CASE WHEN dp.QuantityShortage > 0 THEN dp.ExpectedDeliveryDate ELSE NULL END) AS NextExpectedDeliveryDate,
            STRING_AGG(
                CONCAT(dp.ItemName, N' (Req: ', dp.QuantityRequested, N')'),
                N'; '
            ) WITHIN GROUP (ORDER BY dp.RequisitionDetailID) AS ItemsSummary
        FROM DetailProgress dp
        WHERE dp.RequisitionID = r.RequisitionID
    ) agg
    ORDER BY r.RequestDate DESC, r.RequisitionID DESC;

    SELECT
        rd.RequisitionID,
        rd.RequisitionDetailID,
        rd.ItemID,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        rd.QuantityRequested,
        rd.QuantityApproved,
        ISNULL(res.ActiveReserved, 0) AS QuantityReserved,
        ISNULL(del.DeliveredDone, 0) AS QuantityDelivered,
        CASE
            WHEN r.Status IN (N'Rejected', N'Cancelled')
                 OR rd.Status IN (N'Rejected', N'Cancelled')
                THEN 0
            WHEN r.Status = N'Pending'
                THEN 0
            WHEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                 - ISNULL(res.ActiveReserved, 0)
                 - ISNULL(del.DeliveredDone, 0) > 0
                THEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                     - ISNULL(res.ActiveReserved, 0)
                     - ISNULL(del.DeliveredDone, 0)
            ELSE 0
        END AS QuantityShortage,
        rd.Status AS DetailStatus,
        repf.RepFID,
        repf.Status AS RepFStatus,
        repf.POID,
        repf.POStatus,
        repf.ExpectedDeliveryDate,
        i.ContentSize,
        i.ExpirationDate
    FROM dbo.REQUISITION_DETAILS rd
    INNER JOIN dbo.REQUISITIONS r ON r.RequisitionID = rd.RequisitionID
    INNER JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
    OUTER APPLY
    (
        SELECT SUM(ir.QuantityReserved) AS ActiveReserved
        FROM dbo.INVENTORY_RESERVATIONS ir
        WHERE ir.RequisitionDetailID = rd.RequisitionDetailID
          AND ir.Status = N'Active'
    ) res
    OUTER APPLY
    (
        SELECT SUM(di.Quantity) AS DeliveredDone
        FROM dbo.DELIVERY_ITEMS di
        INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
        WHERE d.RequisitionID = rd.RequisitionID
          AND d.Status = N'Completed'
          AND di.ItemID = rd.ItemID
    ) del
    OUTER APPLY
    (
        SELECT TOP (1)
            rr.RepFID,
            rr.Status,
            po.POID,
            po.Status AS POStatus,
            t.ExpectedDate AS ExpectedDeliveryDate
        FROM dbo.REPLENISHMENT_REQUESTS rr
        LEFT JOIN dbo.PURCHASE_REQUESTS pr ON pr.RepFID = rr.RepFID
        LEFT JOIN dbo.PURCHASE_ORDERS po
            ON (po.PRID = pr.PRID
                OR EXISTS (SELECT 1 FROM dbo.PO_PR_Mapping m WHERE m.POID = po.POID AND m.PRID = pr.PRID))
           AND po.Status NOT IN (N'Rejected', N'Cancelled')
        LEFT JOIN dbo.PURCHASING_PO_TRACKING t ON t.POID = po.POID
        WHERE rr.OriginRequisitionID = rd.RequisitionID
          AND rr.ItemID = rd.ItemID
          AND rr.Status <> N'Cancelled'
        ORDER BY
            CASE WHEN rr.Status = N'Pending' THEN 0 ELSE 1 END,
            rr.RepFID DESC,
            po.POID DESC
    ) repf
    ORDER BY rd.RequisitionID DESC, rd.RequisitionDetailID ASC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_GetStockCard]
    @ActorUserID INT,
    @ItemID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp
            ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p
            ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = 'inventory.view'
    )
        THROW 50604,
            'You do not have permission to print stock cards.',
            1;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.ITEMS
        WHERE ItemID = @ItemID
    )
        RETURN;

    SELECT
        i.ItemID,
        i.ItemCode,
        i.ItemName,
        cat.CategoryName,
        i.UnitOfMeasure,
        i.ReorderPoint,
        i.UnitPrice,
        i.IsActive,
        ISNULL(inv.QuantityOnHand, 0) AS QuantityOnHand,
        ISNULL(inv.QuantityReserved, 0) AS QuantityReserved,
        ISNULL(inv.QuantityOnHand - inv.QuantityReserved, 0) AS QuantityAvailable,
        inv.LastUpdated,
        (
            SELECT SettingValue
            FROM dbo.SYSTEM_SETTINGS
            WHERE SettingKey = 'SalonName'
        ) AS SalonName,
        (
            SELECT SettingValue
            FROM dbo.SYSTEM_SETTINGS
            WHERE SettingKey = 'SalonTagline'
        ) AS SalonTagline,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.ITEMS i
    LEFT JOIN dbo.CATEGORIES cat
        ON cat.CategoryID = i.CategoryID
    LEFT JOIN dbo.INVENTORY inv
        ON inv.ItemID = i.ItemID
    WHERE i.ItemID = @ItemID;

    SELECT
        l.InventoryLogID,
        l.TransactionDate,
        l.TransactionType,
        l.QuantityChange,
        l.PreviousQuantity,
        l.NewQuantity,
        CASE l.ReferenceType
            WHEN 'RECEIVING' THEN 'RR-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN 'REPLENISHMENT' THEN 'RefP-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN 'DELIVERY' THEN 'AR-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN 'REQUISITION' THEN 'RF-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN 'ADJUSTMENT' THEN 'ADJ-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN 'PURCHASE' THEN 'PO-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            ELSE NULL
        END AS ReferenceDisplay,
        CASE l.ReferenceType
            WHEN 'RECEIVING' THEN 'Receiving'
            WHEN 'REPLENISHMENT' THEN 'Replenishment'
            WHEN 'DELIVERY' THEN 'Issuance'
            WHEN 'REQUISITION' THEN 'Requisition'
            WHEN 'ADJUSTMENT' THEN 'Adjustment'
            WHEN 'PURCHASE' THEN 'Purchase'
            ELSE 'System'
        END AS SourceDisplay,
        l.Remarks,
        LTRIM(RTRIM(CONCAT(u.FirstName, ' ', u.LastName))) AS UserName
    FROM dbo.INVENTORY_LOGS l
    LEFT JOIN dbo.USERS u
        ON u.UserID = l.UserID
    WHERE l.ItemID = @ItemID
    ORDER BY l.TransactionDate ASC, l.InventoryLogID ASC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inventory_GetReplenishmentPrint]
    @ActorUserID INT,
    @RepFID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = 'inventory.view'
    )
        THROW 50607,
            'You do not have permission to print replenishment requests.',
            1;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.REPLENISHMENT_REQUESTS
        WHERE RepFID = @RepFID
    )
        RETURN;

    SELECT
        rr.RepFID,
        rr.ItemID,
        i.ItemCode,
        i.ItemName,
        cat.CategoryName,
        i.UnitOfMeasure,
        i.ReorderPoint,
        rr.QuantityNeeded,
        rr.QuantityReceived,
        rr.QuantityNeeded - rr.QuantityReceived AS RemainingQuantity,
        rr.DateGenerated,
        rr.Status,
        rr.OriginRequisitionID,
        LTRIM(RTRIM(CONCAT(originRequestor.FirstName, ' ', originRequestor.LastName))) AS OriginRequestorName,
        ISNULL(inv.QuantityOnHand, 0) AS QuantityOnHand,
        ISNULL(inv.QuantityReserved, 0) AS QuantityReserved,
        ISNULL(inv.QuantityOnHand - inv.QuantityReserved, 0) AS QuantityAvailable,
        po.POID,
        po.POStatus,
        po.SupplierName,
        (
            SELECT SettingValue
            FROM dbo.SYSTEM_SETTINGS
            WHERE SettingKey = 'SalonName'
        ) AS SalonName,
        (
            SELECT SettingValue
            FROM dbo.SYSTEM_SETTINGS
            WHERE SettingKey = 'SalonTagline'
        ) AS SalonTagline,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.REPLENISHMENT_REQUESTS rr
    INNER JOIN dbo.ITEMS i ON i.ItemID = rr.ItemID
    LEFT JOIN dbo.CATEGORIES cat ON cat.CategoryID = i.CategoryID
    LEFT JOIN dbo.INVENTORY inv ON inv.ItemID = rr.ItemID
    LEFT JOIN dbo.REQUISITIONS r ON r.RequisitionID = rr.OriginRequisitionID
    LEFT JOIN dbo.USERS originRequestor ON originRequestor.UserID = r.RequestorUserID
    OUTER APPLY
    (
        SELECT TOP (1)
            po.POID,
            po.Status AS POStatus,
            s.SupplierName
        FROM dbo.PURCHASE_REQUESTS pr
        INNER JOIN dbo.PURCHASE_ORDERS po ON po.PRID = pr.PRID
        INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
        WHERE pr.RepFID = rr.RepFID
        ORDER BY po.POID DESC
    ) po
    WHERE rr.RepFID = @RepFID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_PurchasingWorkspace_Load]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Manage BIT = 0;
    DECLARE @Approve BIT = 0;
    DECLARE @Admin BIT = 0;
    DECLARE @IsStaff BIT = 0;

    SELECT
        @IsStaff =
            CASE
                WHEN r.RoleName = N'Staff' THEN 1
                ELSE 0
            END
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID
    WHERE u.UserID = @ActorUserID
      AND u.IsActive = 1
      AND r.IsActive = 1;

    IF @IsStaff = 0
       AND NOT EXISTS
       (
           SELECT 1
           FROM dbo.USERS u
           INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
           INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
           INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
           WHERE u.UserID = @ActorUserID
             AND u.IsActive = 1
             AND p.PermissionCode IN (N'purchasing.view', N'purchasing.manage')
       )
        THROW 50501, 'You do not have permission to view Purchasing.', 1;

    SELECT
        @Manage = MAX(CASE WHEN p.PermissionCode = N'purchasing.manage' THEN 1 ELSE 0 END),
        @Approve = MAX(CASE WHEN p.PermissionCode = N'requisitions.approve' THEN 1 ELSE 0 END),
        @Admin = MAX(CASE WHEN p.PermissionCode = N'settings.manage' THEN 1 ELSE 0 END)
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
    INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
    INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
    WHERE u.UserID = @ActorUserID
      AND u.IsActive = 1;

    SET @Manage = ISNULL(@Manage, 0);
    SET @Approve = ISNULL(@Approve, 0);
    SET @Admin = ISNULL(@Admin, 0);

    IF @Manage = 1
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;

            DECLARE @LockResult INT;

            EXEC @LockResult = sys.sp_getapplock
                @Resource = N'PurchasingWorkspace',
                @LockMode = 'Exclusive',
                @LockOwner = 'Transaction',
                @LockTimeout = 10000;

            IF @LockResult < 0
                THROW 50502, 'Purchasing is busy. Please refresh again.', 1;

            INSERT INTO dbo.PURCHASING_FOLLOWUPS
            (
                POID,
                ReminderDate,
                Message
            )
            SELECT
                po.POID,
                CAST(SYSDATETIME() AS DATE),
                CONCAT
                (
                    'Please follow up PO #', po.POID,
                    ' for ', po.ItemName,
                    '. Outstanding supplier quantity: ',
                    po.OutstandingQuantity,
                    '. Expected date: ',
                    CONVERT(VARCHAR(10), po.ExpectedDate, 23),
                    '.'
                )
            FROM dbo.vw_PurchasingWorkspacePO po
            WHERE po.Status IN ('Sent to Supplier', 'Partially Delivered')
              AND po.OutstandingQuantity > 0
              AND po.ExpectedDate <= CAST(SYSDATETIME() AS DATE)
              AND NOT EXISTS
              (
                  SELECT 1
                  FROM dbo.PURCHASING_FOLLOWUPS f
                  WHERE f.POID = po.POID
                    AND f.ReminderDate = CAST(SYSDATETIME() AS DATE)
              );

            COMMIT TRANSACTION;
        END TRY
        BEGIN CATCH
            IF XACT_STATE() <> 0
                ROLLBACK TRANSACTION;
            THROW;
        END CATCH;
    END;

    /* Result 1: permissions */
    SELECT
        @Manage AS CanManage,
        @Approve AS CanApprove,
        @Admin AS CanSetBudget;

    /* Result 2: pending replenishments without a PR */
    SELECT
        rr.RepFID,
        i.ItemCode,
        i.ItemName,
        rr.QuantityNeeded - rr.QuantityReceived AS QuantityNeeded,
        rr.QuantityReceived,
        rr.OriginRequisitionID,
        i.UnitOfMeasure,
        i.ContentSize,
        i.ExpirationDate
    FROM dbo.REPLENISHMENT_REQUESTS rr
    INNER JOIN dbo.ITEMS i ON i.ItemID = rr.ItemID
    WHERE rr.Status = 'Pending'
      AND rr.QuantityNeeded > rr.QuantityReceived
      AND
      (
          @IsStaff = 0
          OR EXISTS
          (
              SELECT 1
              FROM dbo.REQUISITIONS rq
              WHERE rq.RequisitionID = rr.OriginRequisitionID
                AND rq.RequestorUserID = @ActorUserID
          )
      )
      AND NOT EXISTS
      (
          SELECT 1
          FROM dbo.REQUISITIONS rq
          WHERE rq.RequisitionID = rr.OriginRequisitionID
            AND rq.Status = 'Cancelled'
      )
      AND NOT EXISTS
      (
          SELECT 1
          FROM dbo.PURCHASE_REQUESTS pr
          WHERE pr.RepFID = rr.RepFID
      )
    ORDER BY rr.DateGenerated, rr.RepFID;

    /* Result 3: purchase requests */
    SELECT
        pr.PRID,
        pr.RepFID,
        i.ItemCode,
        i.ItemName,
        CASE
            WHEN rr.QuantityNeeded > rr.QuantityReceived
                THEN rr.QuantityNeeded - rr.QuantityReceived
            ELSE 0
        END AS QuantityNeeded,
        rr.QuantityNeeded AS OriginalQuantityNeeded,
        rr.QuantityReceived,
        rr.OriginRequisitionID,
        pr.Status,
        CAST
        (
            CASE
                WHEN EXISTS
                (
                    SELECT 1
                    FROM dbo.REQUISITIONS rq
                    WHERE rq.RequisitionID = rr.OriginRequisitionID
                      AND rq.Status = 'Cancelled'
                )
                    THEN 1
                ELSE 0
            END
            AS BIT
        ) AS OriginCancelled,
        pr.DateCreated,
        i.UnitOfMeasure,
        i.ContentSize,
        i.ExpirationDate
    FROM dbo.PURCHASE_REQUESTS pr
    INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
    INNER JOIN dbo.ITEMS i ON i.ItemID = rr.ItemID
    WHERE @IsStaff = 0
    ORDER BY pr.PRID DESC;

    /* Result 4: supplier quotations */
    SELECT
        q.QuotationID,
        q.PRID,
        q.SupplierID,
        s.SupplierName,
        s.IsActive,
        q.QuotedPrice,
        q.IsRecommended
    FROM dbo.SUPPLIER_QUOTATIONS q
    INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = q.SupplierID
    WHERE @IsStaff = 0
    ORDER BY q.PRID, q.QuotedPrice, q.QuotationID;

    /* Result 5: suppliers */
    SELECT
        SupplierID,
        SupplierName,
        Email,
        IsActive
    FROM dbo.SUPPLIERS
    WHERE @IsStaff = 0
    ORDER BY SupplierName;

    /* Result 6: purchase orders */
    SELECT *
    FROM dbo.vw_PurchasingWorkspacePO
    WHERE @IsStaff = 0
    ORDER BY POID DESC;

    /* Result 7: budgets */
    SELECT
        b.BudgetYear,
        b.BudgetAmount,
        ISNULL(c.Committed, 0) AS Committed,
        b.BudgetAmount - ISNULL(c.Committed, 0) AS Remaining
    FROM dbo.PURCHASE_BUDGETS b
    OUTER APPLY
    (
        SELECT SUM(po.TotalAmount) AS Committed
        FROM dbo.PURCHASE_ORDERS po
        WHERE YEAR(po.DateIssued) = b.BudgetYear
          AND po.Status IN ('Approved', 'Sent to Supplier', 'Partially Delivered', 'Delivered')
    ) c
    WHERE b.IsActive = 1
      AND @IsStaff = 0
    ORDER BY b.BudgetYear DESC;

    /* Result 8: delivery checks and receiving status */
    SELECT
        dr.DRID,
        dr.POID,
        tr.SupplierDRNumber,
        dr.DeliveryDate,
        dr.Status,
        dr.Notes,
        d.QuantityDelivered,
        d.QuantityAccepted,
        d.QuantityRejected,
        rm.RMID,
        rm.InventoryUpdated,
        tr.ReplacementRequestedAt
    FROM dbo.DELIVERY_RECEIPTS dr
    LEFT JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    LEFT JOIN dbo.DELIVERY_RECEIPT_DETAILS d ON d.DRID = dr.DRID
    LEFT JOIN dbo.RECEIVING_MEMOS rm ON rm.DRID = dr.DRID
    WHERE @IsStaff = 0
    ORDER BY dr.DRID DESC;

    /* Result 9: follow-up drafts */
    SELECT
        f.*,
        s.SupplierName,
        s.Email
    FROM dbo.PURCHASING_FOLLOWUPS f
    INNER JOIN dbo.PURCHASE_ORDERS po ON po.POID = f.POID
    INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
    WHERE @IsStaff = 0
    ORDER BY f.FollowupID DESC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Purchasing_GetPurchaseOrderPrint]
    @ActorUserID INT,
    @POID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('purchasing.view', 'purchasing.manage', 'receiving.view', 'receiving.manage')
    )
        THROW 50601, 'You do not have permission to print purchase orders.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.PURCHASE_ORDERS WHERE POID = @POID)
        RETURN;

    SELECT
        po.POID,
        po.PRID,
        po.Status,
        po.DateIssued,
        po.QuantityOrdered,
        po.UnitPrice,
        po.TotalAmount,
        t.ExpectedDate,
        t.DispatchedAt,
        t.DecisionReason,
        s.SupplierCode,
        s.SupplierName,
        LTRIM(RTRIM(CONCAT(
            s.ContactPersonFirstName, ' ',
            ISNULL(s.ContactPersonMiddleName + ' ', ''),
            s.ContactPersonLastName
        ))) AS SupplierContact,
        s.Phone AS SupplierPhone,
        s.Email AS SupplierEmail,
        s.Address AS SupplierAddress,
        rr.RepFID,
        rr.OriginRequisitionID,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        cat.CategoryName,
        LTRIM(RTRIM(CONCAT(approver.FirstName, ' ', approver.LastName))) AS ApprovedByName,
        LTRIM(RTRIM(CONCAT(creator.FirstName, ' ', creator.LastName))) AS RequestedByName,
        ISNULL(a.AcceptedQuantity, 0) AS AcceptedQuantity,
        po.QuantityOrdered - ISNULL(a.AcceptedQuantity, 0) AS OutstandingQuantity,
        ISNULL(m.StockedQuantity, 0) AS StockedQuantity,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonName') AS SalonName,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.PURCHASE_ORDERS po
    INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
    INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
    INNER JOIN dbo.ITEMS i ON i.ItemID = rr.ItemID
    INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
    LEFT JOIN dbo.CATEGORIES cat ON cat.CategoryID = i.CategoryID
    LEFT JOIN dbo.USERS approver ON approver.UserID = po.ApprovedByUserID
    LEFT JOIN dbo.USERS creator ON creator.UserID = pr.CreatedByUserID
    LEFT JOIN dbo.PURCHASING_PO_TRACKING t ON t.POID = po.POID
    OUTER APPLY
    (
        SELECT SUM(drd.QuantityAccepted) AS AcceptedQuantity
        FROM dbo.DELIVERY_RECEIPTS dr
        INNER JOIN dbo.DELIVERY_RECEIPT_DETAILS drd ON drd.DRID = dr.DRID
        WHERE dr.POID = po.POID
    ) a
    OUTER APPLY
    (
        SELECT SUM(rmd.QuantityReceived) AS StockedQuantity
        FROM dbo.DELIVERY_RECEIPTS dr
        INNER JOIN dbo.RECEIVING_MEMOS rm ON rm.DRID = dr.DRID
        INNER JOIN dbo.RECEIVING_MEMO_DETAILS rmd ON rmd.RMID = rm.RMID
        WHERE dr.POID = po.POID
          AND rm.InventoryUpdated = 1
    ) m
    WHERE po.POID = @POID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Purchasing_GetReturnSlip]
    @ActorUserID INT,
    @DRID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('purchasing.view', 'purchasing.manage', 'receiving.view', 'receiving.manage')
    )
        THROW 50605, 'You do not have permission to print return slips.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.DELIVERY_RECEIPTS WHERE DRID = @DRID)
        RETURN;

    SELECT
        dr.DRID,
        dr.POID,
        tr.SupplierDRNumber,
        dr.DeliveryDate,
        dr.Status,
        dr.Notes,
        s.SupplierCode,
        s.SupplierName,
        LTRIM(RTRIM(CONCAT(
            s.ContactPersonFirstName, ' ',
            ISNULL(s.ContactPersonMiddleName + ' ', ''),
            s.ContactPersonLastName
        ))) AS SupplierContact,
        s.Phone AS SupplierPhone,
        s.Email AS SupplierEmail,
        s.Address AS SupplierAddress,
        po.Status AS POStatus,
        po.QuantityOrdered,
        po.UnitPrice,
        po.TotalAmount,
        rr.RepFID,
        rr.OriginRequisitionID,
        LTRIM(RTRIM(CONCAT(recordedBy.FirstName, ' ', recordedBy.LastName))) AS RecordedByName,
        tr.ReplacementRequestedAt,
        po.QuantityOrdered - ISNULL(a.AcceptedQuantity, 0) AS OutstandingQuantity,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonName') AS SalonName,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline
    FROM dbo.DELIVERY_RECEIPTS dr
    INNER JOIN dbo.PURCHASE_ORDERS po ON po.POID = dr.POID
    INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
    INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
    INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
    LEFT JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    LEFT JOIN dbo.USERS recordedBy ON recordedBy.UserID = tr.RecordedByUserID
    OUTER APPLY
    (
        SELECT SUM(drd.QuantityAccepted) AS AcceptedQuantity
        FROM dbo.DELIVERY_RECEIPTS dr2
        INNER JOIN dbo.DELIVERY_RECEIPT_DETAILS drd ON drd.DRID = dr2.DRID
        WHERE dr2.POID = po.POID
    ) a
    WHERE dr.DRID = @DRID;

    SELECT
        dd.DRDetailID,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        dd.QuantityDelivered,
        dd.QuantityAccepted,
        dd.QuantityRejected,
        dd.Remarks,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.DELIVERY_RECEIPT_DETAILS dd
    INNER JOIN dbo.ITEMS i ON i.ItemID = dd.ItemID
    WHERE dd.DRID = @DRID
    ORDER BY dd.DRDetailID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Purchasing_GetCheckedDRQueue]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('receiving.view', 'receiving.manage')
    )
        THROW 50530, 'Receiving permission is required.', 1;

    SELECT
        dr.DRID,
        dr.POID,
        tr.SupplierDRNumber,
        pr.RepFID,
        dd.ItemID,
        i.ItemCode,
        i.ItemName,
        dd.QuantityAccepted,
        dr.DeliveryDate,
        dr.Notes,
        i.UnitOfMeasure,
        i.ContentSize,
        i.ExpirationDate
    FROM dbo.DELIVERY_RECEIPTS dr
    INNER JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    INNER JOIN dbo.DELIVERY_RECEIPT_DETAILS dd ON dd.DRID = dr.DRID
    INNER JOIN dbo.PURCHASE_ORDERS po ON po.POID = dr.POID
    INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
    INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID AND rr.Status = 'Pending'
    INNER JOIN dbo.ITEMS i ON i.ItemID = dd.ItemID
    WHERE dd.QuantityAccepted > 0
      AND dr.Status <> 'Rejected'
      AND po.Status IN ('Sent to Supplier', 'Partially Delivered')
      AND NOT EXISTS (SELECT 1 FROM dbo.RECEIVING_MEMOS rm WHERE rm.DRID = dr.DRID)
    ORDER BY dr.DeliveryDate, dr.DRID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Receiving_GetItems]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (
        SELECT 1
        FROM USERS u
        INNER JOIN ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'receiving.view'
    )
        THROW 50342, 'You do not have permission to view the receiving items.', 1;

    SELECT i.ItemID, i.ItemCode, i.ItemName, i.UnitOfMeasure,
           inv.QuantityOnHand, (inv.QuantityOnHand - inv.QuantityReserved) AS QuantityAvailable,
           i.ContentSize, i.ExpirationDate
    FROM ITEMS i
    INNER JOIN INVENTORY inv ON inv.ItemID = i.ItemID
    WHERE i.IsActive = 1
    ORDER BY i.ItemName ASC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Receiving_GetPending]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (
        SELECT 1
        FROM USERS u
        INNER JOIN ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'receiving.view'
    )
        THROW 50340, 'You do not have permission to view the receiving queue.', 1;

    SELECT f.RepFID, f.ItemID, i.ItemCode, i.ItemName, i.UnitOfMeasure,
           f.QuantityNeeded, f.DateGenerated,
           inv.QuantityOnHand, (inv.QuantityOnHand - inv.QuantityReserved) AS QuantityAvailable,
           f.QuantityReceived,
           i.ContentSize, i.ExpirationDate
    FROM REPLENISHMENT_REQUESTS f
    INNER JOIN ITEMS i ON i.ItemID = f.ItemID
    INNER JOIN INVENTORY inv ON inv.ItemID = f.ItemID
    WHERE f.Status = 'Pending'
      AND NOT EXISTS
      (
          SELECT 1
          FROM PURCHASE_REQUESTS pr
          INNER JOIN PURCHASE_ORDERS po ON po.PRID = pr.PRID
          WHERE pr.RepFID = f.RepFID
            AND po.Status IN ('Sent to Supplier', 'Partially Delivered')
      )
    ORDER BY f.DateGenerated ASC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Receiving_GetDeliveryCheckData]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN (N'receiving.view', N'receiving.manage')
    )
        THROW 50530, 'Receiving permission is required.', 1;

    SELECT
        v.POID,
        v.PRID,
        v.RepFID,
        v.OriginRequisitionID,
        dbo.fn_FormatRequisitionCode(v.OriginRequisitionID) AS OriginRFCode,
        v.ItemID,
        v.ItemCode,
        v.ItemName,
        v.SupplierID,
        v.SupplierName,
        v.SupplierEmail,
        v.QuantityOrdered,
        v.AcceptedQuantity,
        v.StockedQuantity,
        v.OutstandingQuantity,
        v.Status,
        v.ExpectedDate,
        v.UnitOfMeasure,
        v.ContentSize,
        v.ExpirationDate
    FROM dbo.vw_PurchasingWorkspacePO v
    WHERE v.Status IN (N'Sent to Supplier', N'Partially Delivered')
      AND v.OutstandingQuantity > 0
    ORDER BY v.POID DESC;

    SELECT
        dr.DRID,
        dr.POID,
        tr.SupplierDRNumber,
        dr.DeliveryDate,
        dr.Status,
        dr.Notes,
        ISNULL(d.QuantityDelivered, 0) AS QuantityDelivered,
        ISNULL(d.QuantityAccepted, 0) AS QuantityAccepted,
        ISNULL(d.QuantityRejected, 0) AS QuantityRejected,
        rm.RMID,
        ISNULL(rm.InventoryUpdated, CAST(0 AS BIT)) AS InventoryUpdated,
        tr.ReplacementRequestedAt,
        v.ItemCode,
        v.ItemName,
        v.SupplierName,
        v.SupplierEmail,
        ISNULL(v.OutstandingQuantity, 0) AS POOutstandingQuantity,
        v.Status AS POStatus,
        v.UnitOfMeasure,
        v.ContentSize,
        v.ExpirationDate
    FROM dbo.DELIVERY_RECEIPTS dr
    LEFT JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    LEFT JOIN dbo.DELIVERY_RECEIPT_DETAILS d ON d.DRID = dr.DRID
    LEFT JOIN dbo.RECEIVING_MEMOS rm ON rm.DRID = dr.DRID
    LEFT JOIN dbo.vw_PurchasingWorkspacePO v ON v.POID = dr.POID
    ORDER BY dr.DRID DESC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Receiving_GetPrint]
    @ActorUserID INT,
    @InventoryLogID BIGINT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('receiving.view', 'receiving.manage')
    )
        THROW 50603, 'You do not have permission to print receiving reports.', 1;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.INVENTORY_LOGS
        WHERE InventoryLogID = @InventoryLogID
          AND TransactionType = 'Stock In'
    )
        RETURN;

    SELECT
        l.InventoryLogID,
        l.TransactionDate,
        l.TransactionType,
        l.QuantityChange,
        l.PreviousQuantity,
        l.NewQuantity,
        l.Remarks,
        l.ReferenceType,
        l.ReferenceID,
        CASE
            WHEN l.ReferenceType = 'RECEIVING' AND l.ReferenceID IS NOT NULL
                THEN 'RR-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            WHEN l.ReferenceType = 'REPLENISHMENT' AND l.ReferenceID IS NOT NULL
                THEN 'RefP-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
            ELSE NULL
        END AS ReferenceDisplay,
        CASE
            WHEN l.ReferenceType = 'REPLENISHMENT' THEN 'Replenishment'
            ELSE 'Manual receipt'
        END AS SourceDisplay,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        cat.CategoryName,
        LTRIM(RTRIM(CONCAT(receivedBy.FirstName, ' ', receivedBy.LastName))) AS ReceivedByName,
        rr.RepFID,
        rr.DateGenerated,
        rr.QuantityNeeded,
        rr.QuantityReceived,
        rr.Status AS RepFStatus,
        rr.OriginRequisitionID,
        po.POID,
        po.POStatus,
        po.SupplierName,
        po.SupplierDRNumber,
        po.DeliveryDate,
        po.DeliveryNotes,
        po.QuantityDelivered,
        po.QuantityAccepted,
        po.QuantityRejected,
        inv.QuantityOnHand,
        inv.QuantityReserved,
        ISNULL(inv.QuantityOnHand - inv.QuantityReserved, 0) AS QuantityAvailable,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonName') AS SalonName,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.INVENTORY_LOGS l
    INNER JOIN dbo.ITEMS i ON i.ItemID = l.ItemID
    LEFT JOIN dbo.CATEGORIES cat ON cat.CategoryID = i.CategoryID
    LEFT JOIN dbo.USERS receivedBy ON receivedBy.UserID = l.UserID
    LEFT JOIN dbo.REPLENISHMENT_REQUESTS rr
        ON l.ReferenceType = 'REPLENISHMENT' AND rr.RepFID = l.ReferenceID
    LEFT JOIN dbo.INVENTORY inv ON inv.ItemID = l.ItemID
    OUTER APPLY
    (
        SELECT TOP (1)
            po.POID,
            po.Status AS POStatus,
            s.SupplierName,
            tr.SupplierDRNumber,
            dr.DeliveryDate,
            dr.Notes AS DeliveryNotes,
            dd.QuantityDelivered,
            dd.QuantityAccepted,
            dd.QuantityRejected
        FROM dbo.PURCHASE_ORDERS po
        INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
        INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
        LEFT JOIN dbo.DELIVERY_RECEIPTS dr ON dr.POID = po.POID
        LEFT JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
        LEFT JOIN dbo.DELIVERY_RECEIPT_DETAILS dd ON dd.DRID = dr.DRID
        WHERE rr.RepFID IS NOT NULL
          AND pr.RepFID = rr.RepFID
        ORDER BY po.POID DESC, dr.DRID DESC
    ) po
    WHERE l.InventoryLogID = @InventoryLogID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Delivery_GetOverview]
    @ActorUserID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = N'delivery.view'
    )
        THROW 50400, 'You do not have permission to view deliveries.', 1;

    DECLARE @CanManage BIT = dbo.fn_DeliveryCanManage(@ActorUserID);

    ;WITH LineSplit AS
    (
        SELECT
            rd.RequisitionID,
            rd.RequisitionDetailID,
            rd.ItemID,
            i.ItemName,
            dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay,
            ISNULL(rd.QuantityApproved, rd.QuantityRequested) AS TargetQty,
            ISNULL(res.ActiveReserved, 0) AS ActiveReserved,
            ISNULL(openAr.OpenQty, 0) AS OpenARQty,
            ISNULL(doneAr.DoneQty, 0) AS DeliveredDone,
            CASE
                WHEN ISNULL(res.ActiveReserved, 0) - ISNULL(openAr.OpenQty, 0) > 0
                    THEN ISNULL(res.ActiveReserved, 0) - ISNULL(openAr.OpenQty, 0)
                ELSE 0
            END AS DeliverableQty,
            CASE
                WHEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                     - ISNULL(res.ActiveReserved, 0)
                     - ISNULL(doneAr.DoneQty, 0) > 0
                    THEN ISNULL(rd.QuantityApproved, rd.QuantityRequested)
                         - ISNULL(res.ActiveReserved, 0)
                         - ISNULL(doneAr.DoneQty, 0)
                ELSE 0
            END AS ShortageQty,
            eta.ExpectedDate
        FROM dbo.REQUISITION_DETAILS rd
        INNER JOIN dbo.REQUISITIONS r ON r.RequisitionID = rd.RequisitionID
        INNER JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
        OUTER APPLY
        (
            SELECT SUM(ir.QuantityReserved) AS ActiveReserved
            FROM dbo.INVENTORY_RESERVATIONS ir
            WHERE ir.RequisitionDetailID = rd.RequisitionDetailID
              AND ir.Status = N'Active'
        ) res
        OUTER APPLY
        (
            SELECT SUM(di.Quantity) AS OpenQty
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
            WHERE d.RequisitionID = rd.RequisitionID
              AND d.Status IN (N'Generated', N'Issued')
              AND di.ItemID = rd.ItemID
        ) openAr
        OUTER APPLY
        (
            SELECT SUM(di.Quantity) AS DoneQty
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
            WHERE d.RequisitionID = rd.RequisitionID
              AND d.Status = N'Completed'
              AND di.ItemID = rd.ItemID
        ) doneAr
        OUTER APPLY
        (
            SELECT TOP (1) t.ExpectedDate
            FROM dbo.REPLENISHMENT_REQUESTS rr
            LEFT JOIN dbo.PURCHASE_REQUESTS pr ON pr.RepFID = rr.RepFID
            LEFT JOIN dbo.PURCHASE_ORDERS po
                ON (po.PRID = pr.PRID
                    OR EXISTS (SELECT 1 FROM dbo.PO_PR_Mapping m WHERE m.POID = po.POID AND m.PRID = pr.PRID))
               AND po.Status NOT IN (N'Rejected', N'Cancelled')
            LEFT JOIN dbo.PURCHASING_PO_TRACKING t ON t.POID = po.POID
            WHERE rr.OriginRequisitionID = rd.RequisitionID
              AND rr.ItemID = rd.ItemID
              AND rr.Status = N'Pending'
            ORDER BY po.POID DESC, rr.RepFID DESC
        ) eta
        WHERE @CanManage = 1
          AND r.Status = N'Approved'
          AND rd.Status NOT IN (N'Cancelled', N'Rejected')
    )
    SELECT
        r.RequisitionID,
        CONCAT(reqUser.FirstName, N' ', reqUser.LastName) AS RequestorName,
        r.RequestDate,
        r.RequiredDate,
        r.Justification,
        (
            SELECT STRING_AGG(
                CONCAT(ls.ItemName, N' [', ls.UnitDisplay, N'] (Qty: ', ls.DeliverableQty, N')'),
                N'; '
            ) WITHIN GROUP (ORDER BY ls.RequisitionDetailID)
            FROM LineSplit ls
            WHERE ls.RequisitionID = r.RequisitionID
              AND ls.DeliverableQty > 0
        ) AS ItemsSummary,
        (
            SELECT STRING_AGG(
                CONCAT(
                    ls.ItemName,
                    N' [', ls.UnitDisplay, N'] (Short: ', ls.ShortageQty,
                    CASE
                        WHEN ls.ExpectedDate IS NOT NULL
                            THEN CONCAT(N', ETA: ', CONVERT(VARCHAR(10), ls.ExpectedDate, 120))
                        ELSE N', In Purchasing'
                    END,
                    N')'
                ),
                N'; '
            ) WITHIN GROUP (ORDER BY ls.RequisitionDetailID)
            FROM LineSplit ls
            WHERE ls.RequisitionID = r.RequisitionID
              AND ls.ShortageQty > 0
        ) AS PendingItemsSummary,
        CAST(
            CASE
                WHEN EXISTS (SELECT 1 FROM LineSplit ls WHERE ls.RequisitionID = r.RequisitionID AND ls.ShortageQty > 0)
                  OR EXISTS (SELECT 1 FROM dbo.DELIVERIES d WHERE d.RequisitionID = r.RequisitionID AND d.Status = N'Completed')
                    THEN 1
                ELSE 0
            END AS BIT
        ) AS IsPartialSplit,
        (
            SELECT MIN(ls.ExpectedDate)
            FROM LineSplit ls
            WHERE ls.RequisitionID = r.RequisitionID
              AND ls.ShortageQty > 0
              AND ls.ExpectedDate IS NOT NULL
        ) AS NextExpectedDate
    FROM dbo.REQUISITIONS r
    INNER JOIN dbo.USERS reqUser ON reqUser.UserID = r.RequestorUserID
    WHERE @CanManage = 1
      AND r.Status = N'Approved'
      AND EXISTS (
          SELECT 1
          FROM LineSplit ls
          WHERE ls.RequisitionID = r.RequisitionID
            AND ls.DeliverableQty > 0
      )
    ORDER BY r.RequestDate DESC, r.RequisitionID DESC;

    SELECT
        d.DeliveryID,
        d.ARCode,
        d.RequisitionID,
        CONCAT(reqUser.FirstName, ' ', reqUser.LastName) AS RequestorName,
        d.GeneratedDate,
        d.IssuedDate,
        d.SignedDate,
        CONCAT(signedUser.FirstName, ' ', signedUser.LastName) AS SignedByName,
        d.DiscrepancyNotes,
        d.Status,
        (
            SELECT STRING_AGG
            (
                CONCAT
                (
                    i.ItemName,
                    N' [', dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize), N'] (Qty: ',
                    CAST(di.Quantity AS NVARCHAR(20)),
                    N')'
                ),
                N'; '
            ) WITHIN GROUP (ORDER BY di.DeliveryItemID)
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.ITEMS i ON i.ItemID = di.ItemID
            WHERE di.DeliveryID = d.DeliveryID
        ) AS ItemsSummary,
        CAST(CASE WHEN d.ESignatureData IS NULL THEN 0 ELSE 1 END AS BIT) AS HasSignature,
        CAST(
            CASE
                WHEN NULLIF(LTRIM(RTRIM(d.DiscrepancyNotes)), N'') IS NOT NULL
                 AND d.DiscrepancyResolvedAt IS NULL
                    THEN 1
                ELSE 0
            END AS BIT
        ) AS HasUnresolvedDiscrepancy,
        d.DiscrepancyResolvedAt,
        dbo.fn_DeliveryCanAcknowledge(@ActorUserID, d.DeliveryID) AS CanAcknowledge,
        d.CorrectedAt,
        d.CorrectionNotes,
        CONCAT(correctedUser.FirstName, ' ', correctedUser.LastName) AS CorrectedByName
    FROM dbo.DELIVERIES d
    INNER JOIN dbo.USERS reqUser ON reqUser.UserID = d.RequestorUserID
    LEFT JOIN dbo.USERS signedUser ON signedUser.UserID = d.SignedByUserID
    LEFT JOIN dbo.USERS correctedUser ON correctedUser.UserID = d.CorrectedByUserID
    WHERE @CanManage = 1
       OR d.RequestorUserID = @ActorUserID
    ORDER BY d.GeneratedDate DESC, d.DeliveryID DESC;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Delivery_GetReceipt]
    @ActorUserID INT,
    @DeliveryID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = N'delivery.view'
    )
        THROW 50600, 'You do not have permission to view acknowledgement receipts.', 1;

    DECLARE @CanManage BIT = dbo.fn_DeliveryCanManage(@ActorUserID);
    DECLARE @OwnerID INT;

    SELECT @OwnerID = d.RequestorUserID
    FROM dbo.DELIVERIES d
    WHERE d.DeliveryID = @DeliveryID;

    IF @OwnerID IS NULL
        RETURN;

    IF @CanManage = 0 AND @OwnerID <> @ActorUserID
        THROW 50600, 'You can only print acknowledgement receipts for your own requisitions.', 1;

    SELECT
        d.DeliveryID,
        d.ARCode,
        d.RequisitionID,
        LTRIM(RTRIM(CONCAT(reqUser.FirstName, ' ', reqUser.LastName))) AS RequestorName,
        LTRIM(RTRIM(CONCAT(headUser.FirstName, ' ', headUser.LastName))) AS DepartmentHeadName,
        LTRIM(RTRIM(CONCAT(genUser.FirstName, ' ', genUser.LastName))) AS GeneratedByName,
        LTRIM(RTRIM(CONCAT(signedUser.FirstName, ' ', signedUser.LastName))) AS SignedByName,
        LTRIM(RTRIM(CONCAT(correctedUser.FirstName, ' ', correctedUser.LastName))) AS CorrectedByName,
        r.RequestDate,
        r.RequiredDate,
        r.Justification,
        d.GeneratedDate,
        d.IssuedDate,
        d.SignedDate,
        d.Status,
        d.DiscrepancyNotes,
        d.CorrectionNotes,
        d.ESignatureData AS SignatureData,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonName') AS SalonName,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline,
        LTRIM(RTRIM(CONCAT(issuerUser.FirstName, ' ', issuerUser.LastName))) AS IssuedByName,
        d.IssuedSignatureData,
        r.ApprovedDate AS ApprovalDate,
        r.ApprovalSignatureData
    FROM dbo.DELIVERIES d
    INNER JOIN dbo.REQUISITIONS r ON r.RequisitionID = d.RequisitionID
    INNER JOIN dbo.USERS reqUser ON reqUser.UserID = d.RequestorUserID
    LEFT JOIN dbo.USERS headUser ON headUser.UserID = r.DepartmentHeadUserID
    INNER JOIN dbo.USERS genUser ON genUser.UserID = d.GeneratedByUserID
    LEFT JOIN dbo.USERS signedUser ON signedUser.UserID = d.SignedByUserID
    LEFT JOIN dbo.USERS correctedUser ON correctedUser.UserID = d.CorrectedByUserID
    LEFT JOIN dbo.USERS issuerUser ON issuerUser.UserID = d.IssuedByUserID
    WHERE d.DeliveryID = @DeliveryID;

    SELECT
        di.DeliveryItemID,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        di.Quantity,
        i.ContentSize,
        i.ExpirationDate
    FROM dbo.DELIVERY_ITEMS di
    INNER JOIN dbo.ITEMS i ON i.ItemID = di.ItemID
    WHERE di.DeliveryID = @DeliveryID
    ORDER BY di.DeliveryItemID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Requisition_GetPrint]
    @ActorUserID INT,
    @RequisitionID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('requisitions.view', 'requisitions.create', 'requisitions.approve')
    )
        THROW 50602, 'You do not have permission to print requisition forms.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.REQUISITIONS WHERE RequisitionID = @RequisitionID)
        RETURN;

    SELECT
        r.RequisitionID,
        LTRIM(RTRIM(CONCAT(requestor.FirstName, ' ', requestor.LastName))) AS RequestorName,
        requestor.Email AS RequestorEmail,
        CASE
            WHEN head.UserID IS NULL THEN NULL
            ELSE LTRIM(RTRIM(CONCAT(head.FirstName, ' ', head.LastName)))
        END AS DepartmentHeadName,
        r.RequestDate,
        r.RequiredDate,
        r.Status,
        r.Justification,
        r.RejectionReason,
        r.ApprovedDate,
        r.ApprovalSignatureData,
        r.ArchivedAt,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonName') AS SalonName,
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline,
        del.ReceivedByName,
        del.ReceivedDate,
        del.ReceivedSignatureData
    FROM dbo.REQUISITIONS r
    INNER JOIN dbo.USERS requestor ON requestor.UserID = r.RequestorUserID
    LEFT JOIN dbo.USERS head ON head.UserID = r.DepartmentHeadUserID
    OUTER APPLY
    (
        SELECT TOP (1)
            LTRIM(RTRIM(CONCAT(su.FirstName, ' ', su.LastName))) AS ReceivedByName,
            d.SignedDate AS ReceivedDate,
            d.ESignatureData AS ReceivedSignatureData
        FROM dbo.DELIVERIES d
        LEFT JOIN dbo.USERS su ON su.UserID = ISNULL(d.SignedByUserID, d.RequestorUserID)
        WHERE d.RequisitionID = r.RequisitionID
          AND d.Status = N'Completed'
        ORDER BY d.SignedDate DESC, d.DeliveryID DESC
    ) del
    WHERE r.RequisitionID = @RequisitionID;

    SELECT
        rd.RequisitionDetailID,
        i.ItemCode,
        i.ItemName,
        i.UnitOfMeasure,
        rd.QuantityRequested,
        rd.QuantityApproved,
        rd.Status AS DetailStatus,
        i.ContentSize,
        i.ExpirationDate,
        dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize) AS UnitDisplay
    FROM dbo.REQUISITION_DETAILS rd
    INNER JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
    WHERE rd.RequisitionID = @RequisitionID
    ORDER BY rd.RequisitionDetailID;
END;
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Report_Inventory]
    @ActorUserID INT,
    @ReportCode VARCHAR(50),
    @DateFrom DATE = NULL,
    @DateTo DATE = NULL,
    @AsOfDate DATE = NULL,
    @CategoryID INT = NULL,
    @ItemID INT = NULL,
    @Status NVARCHAR(50) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode IN ('inventory.view', 'receiving.view', 'purchasing.view', 'reports.view')
    )
        THROW 50802, 'You do not have permission to view inventory reports.', 1;

    DECLARE @EffectiveTo DATETIME2(0) =
        CASE WHEN @DateTo IS NOT NULL THEN DATEADD(SECOND, 86399, CAST(@DateTo AS DATETIME2(0))) ELSE NULL END;

    DECLARE @FilterDesc NVARCHAR(500) = CONCAT(
        'From=', ISNULL(CONVERT(VARCHAR(10), @DateFrom, 23), 'All'),
        '; To=', ISNULL(CONVERT(VARCHAR(10), @DateTo, 23), 'All'),
        '; AsOf=', ISNULL(CONVERT(VARCHAR(10), @AsOfDate, 23), 'Current'),
        '; ItemID=', ISNULL(CAST(@ItemID AS VARCHAR(20)), 'All'),
        '; CategoryID=', ISNULL(CAST(@CategoryID AS VARCHAR(20)), 'All'),
        '; Status=', ISNULL(@Status, 'All')
    );

    DECLARE @RowCount INT = 0;

    IF @ReportCode IN ('INV_STOCK_CARD', 'INV_MOVEMENT_LEDGER', 'INV_ADJUSTMENTS')
    BEGIN
        DECLARE @Movements TABLE
        (
            InventoryLogID BIGINT,
            TransactionDate DATETIME2(0),
            ItemCode VARCHAR(30),
            ItemName NVARCHAR(200),
            CategoryName NVARCHAR(100),
            UnitOfMeasure NVARCHAR(90),
            TransactionType VARCHAR(40),
            ReferenceDisplay VARCHAR(40),
            SourceDisplay VARCHAR(30),
            PreviousQuantity INT,
            QuantityChange INT,
            NewQuantity INT,
            ActorName NVARCHAR(200),
            Remarks NVARCHAR(1000)
        );

        INSERT INTO @Movements
        SELECT
            l.InventoryLogID,
            l.TransactionDate,
            i.ItemCode,
            i.ItemName,
            ISNULL(c.CategoryName, N'Uncategorized'),
            dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize),
            l.TransactionType,
            CASE l.ReferenceType
                WHEN 'RECEIVING' THEN 'RR-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                WHEN 'REPLENISHMENT' THEN 'RepF-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                WHEN 'DELIVERY' THEN 'AR-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                WHEN 'REQUISITION' THEN 'RF-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                WHEN 'ADJUSTMENT' THEN 'ADJ-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                WHEN 'PURCHASE' THEN 'PO-' + RIGHT('0000' + CAST(l.ReferenceID AS VARCHAR(10)), 4)
                ELSE N'—'
            END,
            CASE l.ReferenceType
                WHEN 'RECEIVING' THEN 'Receiving'
                WHEN 'REPLENISHMENT' THEN 'Replenishment'
                WHEN 'DELIVERY' THEN 'Issuance'
                WHEN 'REQUISITION' THEN 'Requisition'
                WHEN 'ADJUSTMENT' THEN 'Adjustment'
                WHEN 'PURCHASE' THEN 'Purchase'
                ELSE 'System'
            END,
            l.PreviousQuantity,
            l.QuantityChange,
            l.NewQuantity,
            LTRIM(RTRIM(CONCAT(u.FirstName, ' ', u.LastName))),
            l.Remarks
        FROM dbo.INVENTORY_LOGS l
        INNER JOIN dbo.ITEMS i ON i.ItemID = l.ItemID
        LEFT JOIN dbo.CATEGORIES c ON c.CategoryID = i.CategoryID
        LEFT JOIN dbo.USERS u ON u.UserID = l.UserID
        WHERE (@ItemID IS NULL OR l.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID)
          AND (@DateFrom IS NULL OR l.TransactionDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@EffectiveTo IS NULL OR l.TransactionDate <= @EffectiveTo)
          AND (
              @ReportCode <> 'INV_ADJUSTMENTS'
              OR l.TransactionType = 'Adjustment'
              OR l.ReferenceType = 'ADJUSTMENT'
          )
          AND (NULLIF(@Status, '') IS NULL OR l.TransactionType = @Status);

        SELECT @RowCount = COUNT(*) FROM @Movements;

        SELECT
            @RowCount AS TotalMovements,
            ISNULL(SUM(CASE WHEN QuantityChange > 0 THEN QuantityChange ELSE 0 END), 0) AS TotalStockIn,
            ISNULL(SUM(CASE WHEN QuantityChange < 0 THEN -QuantityChange ELSE 0 END), 0) AS TotalStockOut,
            ISNULL(SUM(QuantityChange), 0) AS NetChange
        FROM @Movements;

        SELECT *
        FROM @Movements
        ORDER BY
            CASE WHEN @ReportCode = 'INV_STOCK_CARD' THEN TransactionDate END ASC,
            CASE WHEN @ReportCode = 'INV_STOCK_CARD' THEN InventoryLogID END ASC,
            TransactionDate DESC,
            InventoryLogID DESC;
    END
    ELSE IF @ReportCode IN ('INV_STOCK_POSITION', 'INV_LOW_STOCK')
    BEGIN
        DECLARE @AsOfEnd DATETIME2(0) =
            CASE WHEN @AsOfDate IS NOT NULL THEN DATEADD(SECOND, 86399, CAST(@AsOfDate AS DATETIME2(0))) ELSE NULL END;

        DECLARE @Positions TABLE
        (
            ItemID INT,
            ItemCode VARCHAR(30),
            ItemName NVARCHAR(200),
            CategoryName NVARCHAR(100),
            UnitOfMeasure NVARCHAR(90),
            ContentSize NVARCHAR(40),
            ExpirationDate DATE,
            UnitPrice DECIMAL(18,2),
            ReorderPoint INT,
            QuantityOnHand INT,
            QuantityReserved INT,
            QuantityAvailable INT,
            InventoryValue DECIMAL(18,2),
            StockStatus VARCHAR(30),
            SuggestedReorder INT,
            LastUpdated DATETIME2(0)
        );

        INSERT INTO @Positions
        SELECT
            i.ItemID,
            i.ItemCode,
            i.ItemName,
            ISNULL(c.CategoryName, N'Uncategorized'),
            dbo.fn_FormatUnitWithContent(i.UnitOfMeasure, i.ContentSize),
            i.ContentSize,
            i.ExpirationDate,
            i.UnitPrice,
            i.ReorderPoint,
            pos.OnHandAsOf,
            pos.ReservedQty,
            pos.AvailableAsOf,
            CAST(pos.OnHandAsOf AS DECIMAL(18,2)) * i.UnitPrice,
            CASE
                WHEN i.IsActive = 0 THEN 'Inactive'
                WHEN pos.OnHandAsOf <= 0 THEN 'No stock'
                WHEN pos.AvailableAsOf <= 0 THEN 'Fully reserved'
                WHEN pos.AvailableAsOf <= i.ReorderPoint THEN 'Low stock'
                ELSE 'OK'
            END,
            CASE
                WHEN pos.AvailableAsOf <= i.ReorderPoint
                    THEN (i.ReorderPoint - pos.AvailableAsOf) + CASE WHEN i.ReorderPoint > 0 THEN i.ReorderPoint ELSE 5 END
                ELSE 0
            END,
            inv.LastUpdated
        FROM dbo.ITEMS i
        LEFT JOIN dbo.CATEGORIES c ON c.CategoryID = i.CategoryID
        LEFT JOIN dbo.INVENTORY inv ON inv.ItemID = i.ItemID
        OUTER APPLY
        (
            SELECT ISNULL(SUM(l.QuantityChange), 0) AS DeltaAfterAsOf
            FROM dbo.INVENTORY_LOGS l
            WHERE @AsOfEnd IS NOT NULL
              AND l.ItemID = i.ItemID
              AND l.TransactionDate > @AsOfEnd
        ) afterLogs
        CROSS APPLY
        (
            SELECT
                CASE
                    WHEN ISNULL(inv.QuantityOnHand, 0) - afterLogs.DeltaAfterAsOf < 0 THEN 0
                    ELSE ISNULL(inv.QuantityOnHand, 0) - afterLogs.DeltaAfterAsOf
                END AS OnHandAsOf,
                ISNULL(inv.QuantityReserved, 0) AS ReservedQty,
                (
                    CASE
                        WHEN ISNULL(inv.QuantityOnHand, 0) - afterLogs.DeltaAfterAsOf < 0 THEN 0
                        ELSE ISNULL(inv.QuantityOnHand, 0) - afterLogs.DeltaAfterAsOf
                    END - ISNULL(inv.QuantityReserved, 0)
                ) AS AvailableAsOf
        ) pos
        WHERE (@ItemID IS NULL OR i.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID)
          AND (
              @ReportCode <> 'INV_LOW_STOCK'
              OR (i.IsActive = 1 AND (pos.OnHandAsOf <= 0 OR pos.AvailableAsOf <= i.ReorderPoint))
          )
          AND (
              NULLIF(@Status, '') IS NULL
              OR (
                  CASE
                      WHEN i.IsActive = 0 THEN 'Inactive'
                      WHEN pos.OnHandAsOf <= 0 THEN 'No stock'
                      WHEN pos.AvailableAsOf <= 0 THEN 'Fully reserved'
                      WHEN pos.AvailableAsOf <= i.ReorderPoint THEN 'Low stock'
                      ELSE 'OK'
                  END
              ) = @Status
          );

        SELECT @RowCount = COUNT(*) FROM @Positions;

        SELECT
            @RowCount AS TotalItems,
            ISNULL(SUM(QuantityOnHand), 0) AS TotalOnHand,
            ISNULL(SUM(QuantityReserved), 0) AS TotalReserved,
            ISNULL(SUM(QuantityAvailable), 0) AS TotalAvailable,
            ISNULL(SUM(InventoryValue), 0) AS TotalValuation,
            ISNULL(SUM(CASE WHEN StockStatus IN ('Low stock', 'No stock', 'Fully reserved') THEN 1 ELSE 0 END), 0) AS LowOrOutCount
        FROM @Positions;

        SELECT
            ItemCode,
            ItemName,
            CategoryName,
            UnitOfMeasure,
            ContentSize,
            ExpirationDate,
            QuantityOnHand,
            QuantityReserved,
            QuantityAvailable,
            ReorderPoint,
            UnitPrice,
            InventoryValue,
            StockStatus,
            SuggestedReorder,
            LastUpdated
        FROM @Positions
        ORDER BY
            CASE WHEN @ReportCode = 'INV_LOW_STOCK' THEN QuantityAvailable END ASC,
            ItemName ASC;
    END
    ELSE
        THROW 50809, 'Unknown inventory report code.', 1;

    EXEC dbo.usp_Report_LogAction
        @ActorUserID = @ActorUserID,
        @ReportCode = @ReportCode,
        @ActionType = 'GENERATE',
        @FilterSummary = @FilterDesc,
        @RowCount = @RowCount;
END;
GO
