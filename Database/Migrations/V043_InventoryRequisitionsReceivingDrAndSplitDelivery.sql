USE JustMakeOverSalonDB;
GO

SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/* ============================================================================
   V043: Inventory Requisitions Visibility, Consistent RF-#### Formatting,
         Supplier Delivery Check in Receiving, and Partial / Split Delivery
   ============================================================================ */

/* 1. Shared deterministic formatter for Requisition reference codes (RF-0001). */
CREATE OR ALTER FUNCTION dbo.fn_FormatRequisitionCode
(
    @RequisitionID INT
)
RETURNS NVARCHAR(20)
WITH SCHEMABINDING
AS
BEGIN
    IF @RequisitionID IS NULL OR @RequisitionID <= 0
        RETURN NULL;

    RETURN CASE
        WHEN @RequisitionID >= 10000
            THEN N'RF-' + CAST(@RequisitionID AS NVARCHAR(12))
        ELSE
            N'RF-' + RIGHT(N'0000' + CAST(@RequisitionID AS NVARCHAR(12)), 4)
    END;
END;
GO

/* ============================================================================
   2. INVENTORY: Direct Requisition Visibility (RF items, qty & procurement ETA)
   ============================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Inventory_GetRequisitions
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
    /* Result set 1: Requisition headers with aggregate quantities and fulfillment status */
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
    ORDER BY
        CASE
            WHEN r.Status = N'Approved' AND ISNULL(agg.TotalReserved, 0) > 0 THEN 0
            WHEN r.Status = N'Approved' THEN 1
            WHEN r.Status = N'Pending' THEN 2
            ELSE 3
        END,
        r.RequiredDate ASC,
        r.RequisitionID DESC;

    /* Result set 2: Per-item detail breakdown for all requisitions */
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
        repf.ExpectedDeliveryDate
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

CREATE OR ALTER PROCEDURE dbo.usp_Inventory_GetOverview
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

    EXEC dbo.usp_Inventory_GetAll @ActorUserID = @ActorUserID;
    EXEC dbo.usp_Inventory_GetCategories @ActorUserID = @ActorUserID;
    EXEC dbo.usp_Inventory_GetReservations @ActorUserID = @ActorUserID;
    EXEC dbo.usp_Inventory_GetRepFs @ActorUserID = @ActorUserID;
    EXEC dbo.usp_Inventory_GetLogs @ActorUserID = @ActorUserID;
    EXEC dbo.usp_Inventory_GetRequisitions @ActorUserID = @ActorUserID;
END;
GO

/* ============================================================================
   3. CONSISTENT RF-0001 CODES IN INVENTORY / REQUISITION NOTIFICATIONS & LOGS
   ============================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Inventory_IssueStock
    @ActorUserID INT,
    @ItemID INT,
    @QuantityRequested INT,
    @RequisitionID INT = NULL,
    @EstimatedRestockDate DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @QuantityRequested IS NULL OR @QuantityRequested <= 0
        THROW 50315, 'The requested quantity must be greater than zero.', 1;

    IF NOT EXISTS (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND (
              p.PermissionCode = N'inventory.update'
              OR (@RequisitionID IS NOT NULL AND p.PermissionCode = N'requisitions.approve')
          )
    )
        THROW 50316, 'You do not have permission to issue stock.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.ITEMS WHERE ItemID = @ItemID AND IsActive = 1)
        THROW 50317, 'The item is inactive or was not found.', 1;

    DECLARE @RequestorUserID INT = @ActorUserID;
    DECLARE @RequisitionDetailID INT = NULL;
    DECLARE @RemainingQty INT = @QuantityRequested;
    DECLARE @RFCode NVARCHAR(20) = dbo.fn_FormatRequisitionCode(@RequisitionID);

    IF @RequisitionID IS NOT NULL
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.REQUISITIONS WHERE RequisitionID = @RequisitionID AND Status = 'Approved')
            THROW 50318, 'Only an approved requisition can be issued stock.', 1;

        SELECT @RequestorUserID = r.RequestorUserID
        FROM dbo.REQUISITIONS r
        WHERE r.RequisitionID = @RequisitionID;

        SELECT TOP (1) @RequisitionDetailID = rd.RequisitionDetailID,
                       @RemainingQty = ISNULL(rd.QuantityApproved, rd.QuantityRequested)
        FROM dbo.REQUISITION_DETAILS rd
        WHERE rd.RequisitionID = @RequisitionID
          AND rd.ItemID = @ItemID
          AND rd.Status IN ('Pending', 'Approved', 'Partially Fulfilled');

        IF @RequisitionDetailID IS NULL
            THROW 50319, 'The requisition does not include this item or it is already fulfilled.', 1;

        DECLARE @AlreadySatisfied INT =
            ISNULL((
                SELECT SUM(r.QuantityReserved)
                FROM dbo.INVENTORY_RESERVATIONS r
                WHERE r.RequisitionDetailID = @RequisitionDetailID AND r.Status = 'Active'
            ), 0)
            + ISNULL((
                SELECT SUM(di.Quantity)
                FROM dbo.DELIVERY_ITEMS di
                INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
                WHERE d.RequisitionID = @RequisitionID
                  AND d.Status = N'Completed'
                  AND di.ItemID = @ItemID
            ), 0);

        SET @RemainingQty = @RemainingQty - @AlreadySatisfied;

        IF @RemainingQty <= 0
            THROW 50328, 'This requisition item is already fully reserved or delivered.', 1;
    END;

    BEGIN TRANSACTION;

    DECLARE @OnHand INT = (SELECT QuantityOnHand FROM dbo.INVENTORY WHERE ItemID = @ItemID);
    DECLARE @Reserved INT = (SELECT QuantityReserved FROM dbo.INVENTORY WHERE ItemID = @ItemID);
    DECLARE @Available INT = @OnHand - @Reserved;

    IF @Available >= @RemainingQty
    BEGIN
        UPDATE dbo.INVENTORY
        SET QuantityReserved = QuantityReserved + @RemainingQty, LastUpdated = SYSDATETIME()
        WHERE ItemID = @ItemID;

        INSERT INTO dbo.INVENTORY_LOGS (ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity, ReferenceType, ReferenceID, Remarks, TransactionDate)
        VALUES (@ItemID, @ActorUserID, 'Reservation', @RemainingQty, @Reserved, @Reserved + @RemainingQty,
                CASE WHEN @RequisitionID IS NULL THEN 'MANUAL' ELSE 'REQUISITION' END, @RequisitionID,
                CASE WHEN @RequisitionID IS NULL
                     THEN CONCAT('Stock reserved for issuance: ', @RemainingQty, ' unit(s).')
                     ELSE CONCAT('Stock reserved for ', @RFCode, '.')
                END, SYSDATETIME());

        IF @RequisitionDetailID IS NOT NULL
        BEGIN
            UPDATE dbo.REQUISITION_DETAILS
            SET Status = 'Approved'
            WHERE RequisitionDetailID = @RequisitionDetailID;

            INSERT INTO dbo.INVENTORY_RESERVATIONS (RequisitionDetailID, QuantityReserved, ReservationDate, Status)
            VALUES (@RequisitionDetailID, @RemainingQty, SYSDATETIME(), 'Active');
        END;

        INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
        VALUES (@RequestorUserID, 'STOCK_RESERVED', 'Stock reserved',
                CASE WHEN @RFCode IS NOT NULL
                     THEN CONCAT(@RFCode, ': Your requested item has been reserved and is ready for delivery.')
                     ELSE N'Your requested item has been reserved and is ready for delivery.'
                END,
                'REQUISITION', @RequisitionID, 0, SYSDATETIME());

        COMMIT TRANSACTION;

        EXEC dbo.usp_Inventory_CheckReorderPoint @ItemID, @ActorUserID;

        SELECT 'Reserved' AS Outcome, @RemainingQty AS ReservedQuantity, 0 AS ShortageQuantity, NULL AS RepFID;
        RETURN;
    END;

    DECLARE @ShortageQty INT = @RemainingQty - @Available;

    IF @Available > 0
    BEGIN
        UPDATE dbo.INVENTORY
        SET QuantityReserved = QuantityReserved + @Available, LastUpdated = SYSDATETIME()
        WHERE ItemID = @ItemID;

        INSERT INTO dbo.INVENTORY_LOGS (ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity, ReferenceType, ReferenceID, Remarks, TransactionDate)
        VALUES (@ItemID, @ActorUserID, 'Reservation', @Available, @Reserved, @Reserved + @Available,
                CASE WHEN @RequisitionID IS NULL THEN 'MANUAL' ELSE 'REQUISITION' END, @RequisitionID,
                CONCAT(
                    CASE WHEN @RFCode IS NOT NULL THEN CONCAT(@RFCode, ': ') ELSE N'' END,
                    'Partial reservation: only ', @Available, ' of ', @RemainingQty,
                    ' unit(s) available. Replenishment request generated.'),
                SYSDATETIME());

        IF @RequisitionDetailID IS NOT NULL
        BEGIN
            INSERT INTO dbo.INVENTORY_RESERVATIONS (RequisitionDetailID, QuantityReserved, ReservationDate, Status)
            VALUES (@RequisitionDetailID, @Available, SYSDATETIME(), 'Active');
        END;
    END;

    DECLARE @NewRepFID INT = NULL;

    IF @ShortageQty > 0
    BEGIN
        SELECT TOP (1) @NewRepFID = rr.RepFID
        FROM dbo.REPLENISHMENT_REQUESTS rr
        WHERE rr.ItemID = @ItemID
          AND rr.Status = 'Pending'
          AND (rr.OriginRequisitionID IS NULL OR rr.OriginRequisitionID = @RequisitionID)
          AND NOT EXISTS
          (
              SELECT 1 FROM dbo.PURCHASE_REQUESTS pr WHERE pr.RepFID = rr.RepFID
          )
        ORDER BY rr.RepFID;

        IF @NewRepFID IS NOT NULL
        BEGIN
            UPDATE dbo.REPLENISHMENT_REQUESTS
            SET QuantityNeeded = QuantityNeeded + @ShortageQty,
                OriginRequisitionID = COALESCE(OriginRequisitionID, @RequisitionID)
            WHERE RepFID = @NewRepFID;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.REPLENISHMENT_REQUESTS (ItemID, QuantityNeeded, DateGenerated, Status, OriginRequisitionID)
            VALUES (@ItemID, @ShortageQty, SYSDATETIME(), 'Pending', @RequisitionID);
            SET @NewRepFID = SCOPE_IDENTITY();
        END;
    END;

    IF @RequisitionDetailID IS NOT NULL
    BEGIN
        UPDATE dbo.REQUISITION_DETAILS
        SET Status = CASE WHEN @Available > 0 THEN 'Partially Fulfilled' ELSE 'Pending' END
        WHERE RequisitionDetailID = @RequisitionDetailID;
    END;

    DECLARE @RestockDays INT = ISNULL(
        NULLIF((SELECT TOP (1) TRY_CONVERT(INT, SettingValue) FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'DefaultRestockDays'), 0),
        7);
    DECLARE @Estimate DATE = COALESCE(@EstimatedRestockDate, DATEADD(DAY, @RestockDays, CAST(SYSDATETIME() AS DATE)));

    INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
    VALUES (@RequestorUserID, 'STOCK_SHORTAGE', 'Stock shortage on request',
            CONCAT(
                CASE WHEN @RFCode IS NOT NULL
                     THEN CONCAT(@RFCode, ': ')
                     ELSE N''
                END,
                'Only part of your request is available. A replenishment request was generated. Estimated restock date: ',
                CONVERT(VARCHAR(10), @Estimate, 120), '.'),
            CASE WHEN @RequisitionID IS NOT NULL THEN 'REQUISITION' ELSE 'REPLENISHMENT_REQUEST' END,
            COALESCE(@RequisitionID, @NewRepFID),
            0, SYSDATETIME());

    INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
    SELECT DISTINCT u.UserID, 'STOCK_SHORTAGE', 'Stock shortage needs replenishment',
           CONCAT(
               CASE WHEN @RFCode IS NOT NULL THEN CONCAT(@RFCode, ': ') ELSE N'' END,
               'A shortage of ', @ShortageQty, ' unit(s) was noted on an item (',
               i.ItemName, '). A replenishment request was generated.'),
           'REPLENISHMENT_REQUEST', @NewRepFID, 0, SYSDATETIME()
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
    INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
    INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
    INNER JOIN dbo.ITEMS i ON i.ItemID = @ItemID
    WHERE u.IsActive = 1
      AND p.PermissionCode IN (N'purchasing.view', N'inventory.update')
      AND u.UserID <> @RequestorUserID;

    COMMIT TRANSACTION;
    SELECT 'Shortage' AS Outcome, @Available AS ReservedQuantity, @ShortageQty AS ShortageQuantity, @NewRepFID AS RepFID;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Inventory_ReceiveStock
    @ActorUserID INT,
    @ItemID INT,
    @QuantityReceived INT,
    @RepFID INT = NULL,
    @Remarks NVARCHAR(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @QuantityReceived IS NULL OR @QuantityReceived <= 0
        THROW 50320, 'The received quantity must be greater than zero.', 1;

    IF NOT EXISTS (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND u.IsActive = 1
          AND p.PermissionCode = N'receiving.manage'
    )
        THROW 50321, 'You do not have permission to record received stock.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.ITEMS WHERE ItemID = @ItemID AND IsActive = 1)
        THROW 50322, 'The item is inactive or was not found.', 1;

    IF @RepFID IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM dbo.REPLENISHMENT_REQUESTS WHERE RepFID = @RepFID AND ItemID = @ItemID)
        THROW 50323, 'The replenishment request does not match this item.', 1;

    IF @RepFID IS NOT NULL
    BEGIN
        DECLARE @RepFRemaining INT = (
            SELECT f.QuantityNeeded - f.QuantityReceived
            FROM dbo.REPLENISHMENT_REQUESTS f
            WHERE f.RepFID = @RepFID AND f.Status = N'Pending'
        );

        IF @RepFRemaining IS NULL
            THROW 50410, 'The replenishment request is no longer pending.', 1;

        IF @QuantityReceived > @RepFRemaining
            THROW 50411, 'The received quantity cannot exceed the remaining needed quantity for this replenishment request.', 1;
    END;

    BEGIN TRANSACTION;

    DECLARE @OnHand INT = (SELECT QuantityOnHand FROM dbo.INVENTORY WITH (UPDLOCK, HOLDLOCK) WHERE ItemID = @ItemID);

    UPDATE dbo.INVENTORY
    SET QuantityOnHand = QuantityOnHand + @QuantityReceived, LastUpdated = SYSDATETIME()
    WHERE ItemID = @ItemID;

    DECLARE @ReceiveLogID INT;

    INSERT INTO dbo.INVENTORY_LOGS (ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity, ReferenceType, ReferenceID, Remarks, TransactionDate)
    VALUES (@ItemID, @ActorUserID, 'Stock In', @QuantityReceived, @OnHand, @OnHand + @QuantityReceived,
            CASE WHEN @RepFID IS NULL THEN 'RECEIVING' ELSE 'REPLENISHMENT' END, ISNULL(@RepFID, 0),
            ISNULL(NULLIF(LTRIM(RTRIM(@Remarks)), ''), N'Items received and added to inventory.'), SYSDATETIME());

    SET @ReceiveLogID = SCOPE_IDENTITY();
    UPDATE dbo.INVENTORY_LOGS
    SET ReferenceID = @ReceiveLogID
    WHERE InventoryLogID = @ReceiveLogID AND ReferenceID = 0;

    IF @RepFID IS NOT NULL
    BEGIN
        UPDATE dbo.REPLENISHMENT_REQUESTS
        SET QuantityReceived = QuantityReceived + @QuantityReceived,
            Status = CASE
                WHEN (QuantityReceived + @QuantityReceived) >= QuantityNeeded THEN 'Processed'
                ELSE 'Pending'
            END
        WHERE RepFID = @RepFID AND Status = 'Pending';

        IF NOT EXISTS (SELECT 1 FROM dbo.REPLENISHMENT_REQUESTS WHERE RepFID = @RepFID AND Status = 'Pending')
        BEGIN
            UPDATE dbo.NOTIFICATIONS
            SET IsRead = 1, ReadAt = SYSDATETIME()
            WHERE NotificationType = N'STOCK_SHORTAGE'
              AND RelatedEntityType = N'REPLENISHMENT_REQUEST'
              AND RelatedEntityID = @RepFID
              AND IsRead = 0;
        END;
    END;

    DECLARE @OriginRequisitionID INT = CASE WHEN @RepFID IS NULL THEN NULL ELSE
        (SELECT OriginRequisitionID FROM dbo.REPLENISHMENT_REQUESTS WHERE RepFID = @RepFID) END;

    DECLARE @ExistingActiveResID INT;
    DECLARE @ReservationDetailID INT;
    DECLARE @ReservationRequisitionID INT;
    DECLARE @RemainingNeed INT;
    DECLARE @RequestorUserID INT;
    DECLARE @WaitRFCode NVARCHAR(20);

    /* Unified waiting cursor accounts for both Active reservations AND already-Completed split deliveries! */
    DECLARE waitingCursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT
            res.FirstActiveResID,
            rd.RequisitionDetailID,
            rd.RequisitionID,
            (ISNULL(rd.QuantityApproved, rd.QuantityRequested) - ISNULL(res.ActiveReserved, 0) - ISNULL(del.DeliveredDone, 0)) AS QuantityNeeded,
            req.RequestorUserID
        FROM dbo.REQUISITION_DETAILS rd
        INNER JOIN dbo.REQUISITIONS req ON req.RequisitionID = rd.RequisitionID
        OUTER APPLY
        (
            SELECT
                MIN(r.ReservationID) AS FirstActiveResID,
                ISNULL(SUM(r.QuantityReserved), 0) AS ActiveReserved
            FROM dbo.INVENTORY_RESERVATIONS r
            WHERE r.RequisitionDetailID = rd.RequisitionDetailID
              AND r.Status = N'Active'
        ) res
        OUTER APPLY
        (
            SELECT ISNULL(SUM(di.Quantity), 0) AS DeliveredDone
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID
            WHERE d.RequisitionID = rd.RequisitionID
              AND d.Status = N'Completed'
              AND di.ItemID = rd.ItemID
        ) del
        WHERE rd.ItemID = @ItemID
          AND req.Status = N'Approved'
          AND rd.Status IN (N'Pending', N'Partially Fulfilled', N'Approved')
          AND (ISNULL(rd.QuantityApproved, rd.QuantityRequested) - ISNULL(res.ActiveReserved, 0) - ISNULL(del.DeliveredDone, 0)) > 0
        ORDER BY
            CASE WHEN rd.RequisitionID = @OriginRequisitionID THEN 0 ELSE 1 END,
            req.RequestDate,
            rd.RequisitionDetailID;

    OPEN waitingCursor;
    FETCH NEXT FROM waitingCursor INTO @ExistingActiveResID, @ReservationDetailID, @ReservationRequisitionID, @RemainingNeed, @RequestorUserID;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @AvailableNow INT =
            (SELECT (QuantityOnHand - QuantityReserved) FROM dbo.INVENTORY WHERE ItemID = @ItemID);

        IF @AvailableNow <= 0
            BREAK;

        DECLARE @AllocateQty INT = CASE WHEN @AvailableNow < @RemainingNeed THEN @AvailableNow ELSE @RemainingNeed END;
        SET @WaitRFCode = dbo.fn_FormatRequisitionCode(@ReservationRequisitionID);

        IF @ExistingActiveResID IS NULL
            INSERT INTO dbo.INVENTORY_RESERVATIONS (RequisitionDetailID, QuantityReserved, ReservationDate, Status)
            VALUES (@ReservationDetailID, @AllocateQty, SYSDATETIME(), 'Active');
        ELSE
            UPDATE dbo.INVENTORY_RESERVATIONS
            SET QuantityReserved = QuantityReserved + @AllocateQty
            WHERE ReservationID = @ExistingActiveResID;

        UPDATE dbo.INVENTORY
        SET QuantityReserved = QuantityReserved + @AllocateQty, LastUpdated = SYSDATETIME()
        WHERE ItemID = @ItemID;

        UPDATE dbo.REQUISITION_DETAILS
        SET Status = CASE WHEN (@RemainingNeed - @AllocateQty) = 0 THEN N'Approved' ELSE N'Partially Fulfilled' END
        WHERE RequisitionDetailID = @ReservationDetailID;

        INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
        VALUES (@RequestorUserID, 'STOCK_ALLOCATED', 'Stock allocated to your request',
                CONCAT('Received stock was allocated to ', @WaitRFCode,
                       ' (', @AllocateQty, ' unit(s)). It is ready for delivery.'),
                'REQUISITION', @ReservationRequisitionID, 0, SYSDATETIME());

        /* Notify Delivery staff immediately whenever stock is allocated for any ready/split AR! */
        INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
        SELECT DISTINCT u.UserID, N'REQUISITION_ALLOCATED', N'Requisition ready for delivery',
               CONCAT(@WaitRFCode, N' now has allocated items ready for acknowledgement receipt generation in Delivery.'),
               N'REQUISITION', @ReservationRequisitionID, 0, SYSDATETIME()
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES ro ON ro.RoleID = u.RoleID AND ro.IsActive = 1
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = ro.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.IsActive = 1
          AND u.UserID <> @RequestorUserID
          AND p.PermissionCode = N'delivery.manage'
          AND NOT EXISTS (
              SELECT 1 FROM dbo.NOTIFICATIONS n
              WHERE n.RecipientUserID = u.UserID
                AND n.NotificationType = N'REQUISITION_ALLOCATED'
                AND n.RelatedEntityType = N'REQUISITION'
                AND n.RelatedEntityID = @ReservationRequisitionID
                AND n.IsRead = 0
          );

        FETCH NEXT FROM waitingCursor INTO @ExistingActiveResID, @ReservationDetailID, @ReservationRequisitionID, @RemainingNeed, @RequestorUserID;
    END;

    CLOSE waitingCursor;
    DEALLOCATE waitingCursor;

    COMMIT TRANSACTION;

    DECLARE @OnHandFinal INT = (SELECT QuantityOnHand FROM dbo.INVENTORY WHERE ItemID = @ItemID);
    DECLARE @ReservedFinal INT = (SELECT QuantityReserved FROM dbo.INVENTORY WHERE ItemID = @ItemID);
    DECLARE @AvailableFinal INT = @OnHandFinal - @ReservedFinal;
    DECLARE @ReorderPoint INT = (SELECT ReorderPoint FROM dbo.ITEMS WHERE ItemID = @ItemID);

    IF @AvailableFinal <= @ReorderPoint
       AND (@ReorderPoint - @AvailableFinal) > 0
       AND NOT EXISTS (SELECT 1 FROM dbo.REPLENISHMENT_REQUESTS WHERE ItemID = @ItemID AND Status = 'Pending')
    BEGIN
        INSERT INTO dbo.REPLENISHMENT_REQUESTS (ItemID, QuantityNeeded, DateGenerated, Status)
        VALUES (@ItemID, (@ReorderPoint - @AvailableFinal), SYSDATETIME(), 'Pending');

        INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
        SELECT DISTINCT u.UserID, 'LOW_STOCK', 'Low stock alert',
               'The stock of an item reached its reorder point. A replenishment request was generated.',
               'ITEM', @ItemID, 0, SYSDATETIME()
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.IsActive = 1 AND p.PermissionCode = N'inventory.view';
    END;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Requisition_Approve
    @RequisitionID INT,
    @ApproverUserID INT,
    @Signature NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RequestorUserID INT;
    DECLARE @ItemID INT;
    DECLARE @QuantityRequested INT;
    DECLARE @RFCode NVARCHAR(20) = dbo.fn_FormatRequisitionCode(@RequisitionID);

    BEGIN TRY
        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.USERS u
            INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
            INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
            INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
            WHERE u.UserID = @ApproverUserID
              AND u.IsActive = 1
              AND p.PermissionCode = N'requisitions.approve'
        )
            THROW 50001, 'You do not have permission to approve requisitions.', 1;

        IF NULLIF(LTRIM(RTRIM(@Signature)), N'') IS NULL
            THROW 50004, 'A signature is required before approving the requisition.', 1;

        IF @Signature NOT LIKE N'data:image/%'
            THROW 50005, 'The signature image is not valid.', 1;

        IF LEN(@Signature) > 2000000
            THROW 50006, 'The signature image is too large.', 1;

        BEGIN TRANSACTION;

        SELECT @RequestorUserID = RequestorUserID
        FROM dbo.REQUISITIONS WITH (UPDLOCK, HOLDLOCK)
        WHERE RequisitionID = @RequisitionID
          AND Status = 'Pending';

        IF @RequestorUserID IS NULL
            THROW 50002, 'Requisition not found or is no longer pending.', 1;

        IF @RequestorUserID = @ApproverUserID
            THROW 50007, 'You cannot approve your own requisition. Another authorized approver must review it.', 1;

        IF NOT EXISTS (SELECT 1 FROM dbo.REQUISITION_DETAILS WHERE RequisitionID = @RequisitionID)
            THROW 50003, 'This requisition has no items.', 1;

        UPDATE dbo.REQUISITIONS
        SET
            Status = 'Approved',
            DepartmentHeadUserID = @ApproverUserID,
            ApprovalSignatureData = @Signature,
            ApprovedDate = SYSDATETIME()
        WHERE RequisitionID = @RequisitionID;

        UPDATE dbo.REQUISITION_DETAILS
        SET QuantityApproved = QuantityRequested
        WHERE RequisitionID = @RequisitionID;

        DECLARE requisition_items CURSOR LOCAL FAST_FORWARD FOR
            SELECT ItemID, QuantityRequested
            FROM dbo.REQUISITION_DETAILS
            WHERE RequisitionID = @RequisitionID
            ORDER BY RequisitionDetailID;

        OPEN requisition_items;
        FETCH NEXT FROM requisition_items INTO @ItemID, @QuantityRequested;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC dbo.usp_Inventory_IssueStock
                @ActorUserID = @ApproverUserID,
                @ItemID = @ItemID,
                @QuantityRequested = @QuantityRequested,
                @RequisitionID = @RequisitionID;

            FETCH NEXT FROM requisition_items INTO @ItemID, @QuantityRequested;
        END;

        CLOSE requisition_items;
        DEALLOCATE requisition_items;

        INSERT INTO dbo.USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
        VALUES (@ApproverUserID, @RequestorUserID, 'REQUISITION_APPROVED',
                CONCAT('Approved ', @RFCode));

        INSERT INTO dbo.NOTIFICATIONS
        (
            RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID
        )
        VALUES
        (
            @RequestorUserID, 'REQUISITION_APPROVED', 'Requisition Approved',
            CONCAT(@RFCode, ' has been approved.'),
            'REQUISITION', @RequisitionID
        );

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'requisition_items') >= 0 CLOSE requisition_items;
        IF CURSOR_STATUS('local', 'requisition_items') >= -1 DEALLOCATE requisition_items;
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Requisition_Reject
    @RequisitionID INT,
    @RejectorUserID INT,
    @Reason NVARCHAR(500)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RequestorUserID INT;
    DECLARE @RFCode NVARCHAR(20) = dbo.fn_FormatRequisitionCode(@RequisitionID);

    BEGIN TRY
        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.USERS u
            INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
            INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
            INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
            WHERE u.UserID = @RejectorUserID
              AND u.IsActive = 1
              AND p.PermissionCode = N'requisitions.reject'
        )
            THROW 50004, 'You do not have permission to reject requisitions.', 1;

        IF @Reason IS NULL OR LEN(LTRIM(RTRIM(@Reason))) = 0
            THROW 50005, 'A rejection reason is required.', 1;

        BEGIN TRANSACTION;

        SELECT @RequestorUserID = RequestorUserID
        FROM dbo.REQUISITIONS WITH (UPDLOCK, HOLDLOCK)
        WHERE RequisitionID = @RequisitionID
          AND Status = 'Pending';

        IF @RequestorUserID IS NULL
            THROW 50006, 'Requisition not found or is no longer pending.', 1;

        IF @RequestorUserID = @RejectorUserID
            THROW 50008, 'You cannot reject your own requisition. Another authorized approver must review it.', 1;

        UPDATE dbo.REQUISITIONS
        SET Status = 'Rejected',
            RejectionReason = @Reason,
            DepartmentHeadUserID = @RejectorUserID
        WHERE RequisitionID = @RequisitionID;

        UPDATE dbo.REQUISITION_DETAILS
        SET Status = 'Rejected'
        WHERE RequisitionID = @RequisitionID;

        INSERT INTO dbo.USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
        VALUES (@RejectorUserID, @RequestorUserID, 'REQUISITION_REJECTED',
                CONCAT('Rejected ', @RFCode));

        INSERT INTO dbo.NOTIFICATIONS
        (
            RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID
        )
        VALUES
        (
            @RequestorUserID, 'REQUISITION_REJECTED', 'Requisition Rejected',
            CONCAT(@RFCode, ' was rejected. Reason: ', @Reason),
            'REQUISITION', @RequisitionID
        );

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Requisition_Cancel
    @RequisitionID INT,
    @ActorUserID INT,
    @Reason NVARCHAR(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RequestorUserID INT;
    DECLARE @CurrentStatus VARCHAR(30);
    DECLARE @ActorRole NVARCHAR(50);
    DECLARE @RFCode NVARCHAR(20) = dbo.fn_FormatRequisitionCode(@RequisitionID);

    SELECT @ActorRole = r.RoleName
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
    WHERE u.UserID = @ActorUserID AND u.IsActive = 1;

    IF @ActorRole IS NULL
        THROW 50001, 'You do not have permission to perform this action.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT @RequestorUserID = RequestorUserID, @CurrentStatus = Status
        FROM dbo.REQUISITIONS WITH (UPDLOCK, HOLDLOCK)
        WHERE RequisitionID = @RequisitionID AND Status IN ('Pending', 'Approved');

        IF @RequestorUserID IS NULL
            THROW 50006, 'Requisition not found or can no longer be cancelled.', 1;

        IF @ActorUserID <> @RequestorUserID
            THROW 50007, 'Only the requestor can cancel a requisition.', 1;

        IF @CurrentStatus <> 'Pending'
            THROW 50009, 'Only pending requisitions can be cancelled. Approved requisitions must go through delivery or Purchasing.', 1;

        IF EXISTS (SELECT 1 FROM dbo.DELIVERIES WHERE RequisitionID = @RequisitionID)
            THROW 50008, 'This requisition already has a delivery receipt and cannot be cancelled.', 1;

        DECLARE @ReservationID INT, @DetailID INT, @Qty INT, @ItemID INT, @OnHand INT;
        DECLARE cancel_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT ir.ReservationID, ir.RequisitionDetailID, ir.QuantityReserved, rd.ItemID
            FROM dbo.INVENTORY_RESERVATIONS ir WITH (UPDLOCK, HOLDLOCK)
            INNER JOIN dbo.REQUISITION_DETAILS rd ON rd.RequisitionDetailID = ir.RequisitionDetailID
            WHERE rd.RequisitionID = @RequisitionID AND ir.Status = 'Active';

        OPEN cancel_cursor;
        FETCH NEXT FROM cancel_cursor INTO @ReservationID, @DetailID, @Qty, @ItemID;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT @OnHand = QuantityOnHand FROM dbo.INVENTORY WITH (UPDLOCK, HOLDLOCK) WHERE ItemID = @ItemID;

            UPDATE dbo.INVENTORY
            SET QuantityReserved = CASE WHEN QuantityReserved >= @Qty THEN QuantityReserved - @Qty ELSE 0 END,
                LastUpdated = SYSDATETIME()
            WHERE ItemID = @ItemID;

            UPDATE dbo.INVENTORY_RESERVATIONS
            SET Status = 'Cancelled'
            WHERE ReservationID = @ReservationID AND Status = 'Active';

            INSERT INTO dbo.INVENTORY_LOGS
                (ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity, ReferenceType, ReferenceID, Remarks)
            VALUES
                (@ItemID, @ActorUserID, 'Release', 0, @OnHand, @OnHand, 'Reservation', @ReservationID,
                 CONCAT(@RFCode, ': This reservation was released due to cancellation.'));
            FETCH NEXT FROM cancel_cursor INTO @ReservationID, @DetailID, @Qty, @ItemID;
        END;

        CLOSE cancel_cursor;
        DEALLOCATE cancel_cursor;

        UPDATE dbo.REQUISITION_DETAILS
        SET Status = 'Cancelled'
        WHERE RequisitionID = @RequisitionID AND Status IN ('Pending', 'Approved', 'Partially Fulfilled');

        UPDATE dbo.REQUISITIONS
        SET Status = 'Cancelled', RejectionReason = @Reason
        WHERE RequisitionID = @RequisitionID;

        UPDATE pr
        SET Status = 'Cancelled'
        FROM dbo.PURCHASE_REQUESTS pr
        INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
        WHERE rr.OriginRequisitionID = @RequisitionID
          AND pr.Status IN ('Open', 'Pending Approval', 'Approved', 'Rejected')
          AND NOT EXISTS
          (
              SELECT 1
              FROM dbo.PURCHASE_ORDERS po
              WHERE po.Status NOT IN ('Rejected', 'Cancelled')
                AND
                (
                    po.PRID = pr.PRID
                    OR EXISTS (SELECT 1 FROM dbo.PO_PR_Mapping m WHERE m.POID = po.POID AND m.PRID = pr.PRID)
                )
          );

        UPDATE dbo.REPLENISHMENT_REQUESTS
        SET Status = 'Cancelled'
        WHERE OriginRequisitionID = @RequisitionID
          AND Status = 'Pending';

        UPDATE dbo.NOTIFICATIONS
        SET IsRead = 1, ReadAt = SYSDATETIME()
        WHERE NotificationType IN (N'REQUISITION_ALLOCATED', N'STOCK_ALLOCATED', N'STOCK_SHORTAGE')
          AND RelatedEntityType = N'REQUISITION'
          AND RelatedEntityID = @RequisitionID
          AND IsRead = 0;

        INSERT INTO dbo.USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
        VALUES (@ActorUserID, @RequestorUserID, 'REQUISITION_CANCELLED',
                CONCAT('Cancelled ', @RFCode, '. ', COALESCE(@Reason, 'No additional reason provided.')));

        IF @ActorUserID <> @RequestorUserID
        BEGIN
            INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
            VALUES (@RequestorUserID, 'REQUISITION_CANCELLED', 'Requisition cancelled',
                    CONCAT(@RFCode, ' was cancelled by ', @ActorRole, '. ', COALESCE(@Reason, '')),
                    'REQUISITION', @RequisitionID, 0, SYSDATETIME());
        END;

        INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
        SELECT DISTINCT u.UserID, 'REQUISITION_CANCELLED', 'Requisition cancelled',
               CONCAT(@RFCode, ' was cancelled. ', COALESCE(@Reason, '')),
               'REQUISITION', @RequisitionID, 0, SYSDATETIME()
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
        WHERE u.IsActive = 1
          AND u.UserID <> @ActorUserID
          AND u.UserID <> @RequestorUserID
          AND EXISTS (SELECT 1 FROM dbo.ROLE_PERMISSIONS rp INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID WHERE rp.RoleID = u.RoleID AND p.PermissionCode IN (N'requisitions.approve', N'inventory.update'))
          AND EXISTS (SELECT 1 FROM dbo.ROLE_PERMISSIONS rp INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID WHERE rp.RoleID = u.RoleID AND p.PermissionCode = N'requisitions.view');

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'cancel_cursor') >= 0 CLOSE cancel_cursor;
        IF CURSOR_STATUS('local', 'cancel_cursor') >= -1 DEALLOCATE cancel_cursor;
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ============================================================================
   4. PARTIAL FULFILLMENT & SPLIT DELIVERY (Delivery Overview, GenerateAR,
      Complete, and Ready Notification Trigger)
   ============================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Delivery_GetOverview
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

    /* Result set 1: requisitions with currently allocated deliverable stock
       (supports both full requisitions and partial split deliveries). */
    ;WITH LineSplit AS
    (
        SELECT
            rd.RequisitionID,
            rd.RequisitionDetailID,
            rd.ItemID,
            i.ItemName,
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
                CONCAT(ls.ItemName, N' (Qty: ', ls.DeliverableQty, N')'),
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
                    N' (Short: ', ls.ShortageQty,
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
    ORDER BY r.RequestDate;

    /* Result set 2: acknowledgement receipts (columns kept compatible). */
    SELECT
        d.DeliveryID,
        d.ARCode,
        d.RequisitionID,
        CONCAT(reqUser.FirstName, N' ', reqUser.LastName) AS RequestorName,
        d.GeneratedDate,
        d.IssuedDate,
        d.SignedDate,
        CONCAT(signedUser.FirstName, N' ', signedUser.LastName) AS SignedByName,
        d.DiscrepancyNotes,
        d.Status,
        (
            SELECT STRING_AGG(
                CONCAT(i.ItemName, N' (Qty: ', di.Quantity, N')'),
                N'; '
            ) WITHIN GROUP (ORDER BY di.DeliveryItemID)
            FROM dbo.DELIVERY_ITEMS di
            INNER JOIN dbo.ITEMS i ON i.ItemID = di.ItemID
            WHERE di.DeliveryID = d.DeliveryID
        ) AS ItemsSummary,
        CAST(CASE WHEN d.ESignatureData IS NOT NULL THEN 1 ELSE 0 END AS BIT) AS HasSignature,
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
        CONCAT(corrUser.FirstName, N' ', corrUser.LastName) AS CorrectedByName
    FROM dbo.DELIVERIES d
    INNER JOIN dbo.USERS reqUser ON reqUser.UserID = d.RequestorUserID
    LEFT JOIN dbo.USERS signedUser ON signedUser.UserID = d.SignedByUserID
    LEFT JOIN dbo.USERS corrUser ON corrUser.UserID = d.CorrectedByUserID
    WHERE @CanManage = 1 OR d.RequestorUserID = @ActorUserID
    ORDER BY
        CASE
            WHEN d.Status = N'Issued' THEN 0
            WHEN d.Status = N'Generated' THEN 1
            ELSE 2
        END,
        d.DeliveryID DESC;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Delivery_GenerateAR
    @ActorUserID INT,
    @RequisitionID INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF dbo.fn_DeliveryCanManage(@ActorUserID) = 0
        THROW 50401, 'Only Inventory Staff or Admin can generate acknowledgement receipts.', 1;

    BEGIN TRANSACTION;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.REQUISITIONS WITH (UPDLOCK, HOLDLOCK)
        WHERE RequisitionID = @RequisitionID
          AND Status = N'Approved'
    )
        THROW 50402, 'Only an approved requisition can receive an acknowledgement receipt.', 1;

    DECLARE @ReadyItems TABLE
    (
        RequisitionDetailID INT NOT NULL,
        ItemID INT NOT NULL,
        DeliverableQty INT NOT NULL
    );

    INSERT INTO @ReadyItems (RequisitionDetailID, ItemID, DeliverableQty)
    SELECT
        rd.RequisitionDetailID,
        rd.ItemID,
        (ISNULL(res.ActiveReserved, 0) - ISNULL(openAr.OpenQty, 0)) AS DeliverableQty
    FROM dbo.REQUISITION_DETAILS rd WITH (UPDLOCK, HOLDLOCK)
    OUTER APPLY
    (
        SELECT SUM(ir.QuantityReserved) AS ActiveReserved
        FROM dbo.INVENTORY_RESERVATIONS ir WITH (UPDLOCK, HOLDLOCK)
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
    WHERE rd.RequisitionID = @RequisitionID
      AND rd.Status NOT IN (N'Cancelled', N'Rejected')
      AND (ISNULL(res.ActiveReserved, 0) - ISNULL(openAr.OpenQty, 0)) > 0;

    IF NOT EXISTS (SELECT 1 FROM @ReadyItems)
    BEGIN
        IF EXISTS
        (
            SELECT 1
            FROM dbo.DELIVERIES
            WHERE RequisitionID = @RequisitionID
              AND Status IN (N'Generated', N'Issued')
        )
            THROW 50403, 'All currently allocated items for this requisition are already in an open acknowledgement receipt.', 1;

        IF EXISTS
        (
            SELECT 1
            FROM dbo.REQUISITION_DETAILS
            WHERE RequisitionID = @RequisitionID
              AND Status IN (N'Pending', N'Partially Fulfilled')
        )
            THROW 50404, 'No allocated stock is currently ready for delivery; shortage items remain tracked in Purchasing.', 1;

        THROW 50405, 'This requisition has no deliverable allocated items.', 1;
    END;

    DECLARE @MaxNum INT =
    (
        SELECT MAX(TRY_CAST(SUBSTRING(ARCode, 4, 10) AS INT))
        FROM dbo.DELIVERIES
        WHERE ARCode LIKE 'AR-[0-9]%'
    );

    DECLARE @ARCode VARCHAR(30) =
        'AR-' + RIGHT('0000' + CAST(ISNULL(@MaxNum, 0) + 1 AS VARCHAR(10)), 4);

    WHILE EXISTS (SELECT 1 FROM dbo.DELIVERIES WHERE ARCode = @ARCode)
    BEGIN
        SET @MaxNum = ISNULL(@MaxNum, 0) + 1;
        SET @ARCode = 'AR-' + RIGHT('0000' + CAST(@MaxNum AS VARCHAR(10)), 4);
    END;

    DECLARE @RequestorUserID INT =
        (SELECT RequestorUserID FROM dbo.REQUISITIONS WHERE RequisitionID = @RequisitionID);

    INSERT INTO dbo.DELIVERIES
    (
        ARCode,
        RequisitionID,
        RequestorUserID,
        GeneratedByUserID,
        GeneratedDate,
        Status
    )
    VALUES
    (
        @ARCode,
        @RequisitionID,
        @RequestorUserID,
        @ActorUserID,
        SYSDATETIME(),
        N'Generated'
    );

    DECLARE @DeliveryID INT = SCOPE_IDENTITY();

    INSERT INTO dbo.DELIVERY_ITEMS
    (
        DeliveryID,
        RequisitionDetailID,
        ItemID,
        Quantity
    )
    SELECT
        @DeliveryID,
        RequisitionDetailID,
        ItemID,
        DeliverableQty
    FROM @ReadyItems;

    DECLARE @HasRemainingShortage BIT = CASE
        WHEN EXISTS (
            SELECT 1
            FROM dbo.REQUISITION_DETAILS rd
            OUTER APPLY (SELECT ISNULL(SUM(ir.QuantityReserved), 0) AS ActiveReserved FROM dbo.INVENTORY_RESERVATIONS ir WHERE ir.RequisitionDetailID = rd.RequisitionDetailID AND ir.Status = N'Active') res
            OUTER APPLY (SELECT ISNULL(SUM(di.Quantity), 0) AS DoneQty FROM dbo.DELIVERY_ITEMS di INNER JOIN dbo.DELIVERIES d ON d.DeliveryID = di.DeliveryID WHERE d.RequisitionID = rd.RequisitionID AND d.Status = N'Completed' AND di.ItemID = rd.ItemID) doneAr
            WHERE rd.RequisitionID = @RequisitionID
              AND rd.Status NOT IN (N'Cancelled', N'Rejected')
              AND (ISNULL(rd.QuantityApproved, rd.QuantityRequested) - res.ActiveReserved - doneAr.DoneQty) > 0
        ) THEN 1 ELSE 0 END;

    DECLARE @RFCode NVARCHAR(20) = dbo.fn_FormatRequisitionCode(@RequisitionID);

    INSERT INTO dbo.USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
    VALUES
    (
        @ActorUserID,
        @RequestorUserID,
        'DELIVERY_AR_GENERATED',
        CONCAT(
            CASE WHEN @HasRemainingShortage = 1 THEN 'Split acknowledgement receipt ' ELSE 'Acknowledgement receipt ' END,
            @ARCode,
            ' generated for ', @RFCode, '.'
        )
    );

    COMMIT TRANSACTION;

    SELECT
        @DeliveryID AS DeliveryID,
        @ARCode AS ARCode;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Delivery_Complete
    @ActorUserID INT,
    @DeliveryID INT,
    @Signature NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF dbo.fn_DeliveryCanAcknowledge(@ActorUserID, @DeliveryID) = 0
        THROW 50401, 'Only the Requestor of this receipt or an Admin can acknowledge it.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.DELIVERIES WHERE DeliveryID = @DeliveryID AND Status = N'Issued')
        THROW 50409, 'Only an issued acknowledgement receipt can be signed and completed.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM dbo.DELIVERIES
        WHERE DeliveryID = @DeliveryID
          AND IssuedByUserID IS NOT NULL
          AND NULLIF(LTRIM(RTRIM(IssuedSignatureData)), N'') IS NOT NULL
    )
        THROW 50423, 'The items must be issued with an inventory signature before the acknowledgement receipt can be completed.', 1;

    IF NULLIF(LTRIM(RTRIM(@Signature)), N'') IS NULL
        THROW 50410, 'A signature is required before completing the delivery.', 1;

    IF @Signature NOT LIKE N'data:image/%'
        THROW 50411, 'The signature image is not valid.', 1;

    IF LEN(@Signature) > 2000000
        THROW 50412, 'The signature image is too large.', 1;

    IF EXISTS (
        SELECT 1 FROM dbo.DELIVERIES
        WHERE DeliveryID = @DeliveryID
          AND NULLIF(LTRIM(RTRIM(DiscrepancyNotes)), N'') IS NOT NULL
          AND DiscrepancyResolvedAt IS NULL
    )
        THROW 50417, 'A discrepancy is still open. Re-issue the acknowledgement receipt after the item is replaced or the record is corrected.', 1;

    DECLARE
        @RequisitionID INT,
        @RequestorUserID INT,
        @IssuedByUserID INT,
        @ARCode VARCHAR(30),
        @RFCode NVARCHAR(20);

    SELECT
        @RequisitionID = RequisitionID,
        @RequestorUserID = RequestorUserID,
        @IssuedByUserID = IssuedByUserID,
        @ARCode = ARCode
    FROM dbo.DELIVERIES
    WHERE DeliveryID = @DeliveryID;

    SET @RFCode = dbo.fn_FormatRequisitionCode(@RequisitionID);

    BEGIN TRANSACTION;

    DECLARE @ItemID INT, @DetailID INT, @Quantity INT, @OnHand INT, @Reserved INT, @ActiveReserved INT;
    DECLARE @ResID INT, @ResQty INT, @RemainingToConsume INT, @Take INT;

    DECLARE delivery_items CURSOR LOCAL FAST_FORWARD FOR
        SELECT di.ItemID, di.RequisitionDetailID, di.Quantity
        FROM dbo.DELIVERY_ITEMS di
        WHERE di.DeliveryID = @DeliveryID;

    OPEN delivery_items;
    FETCH NEXT FROM delivery_items INTO @ItemID, @DetailID, @Quantity;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @OnHand = QuantityOnHand, @Reserved = QuantityReserved
        FROM dbo.INVENTORY WITH (UPDLOCK, HOLDLOCK)
        WHERE ItemID = @ItemID;

        IF @OnHand IS NULL
            THROW 50405, 'No stock record exists for a delivery item.', 1;

        SET @ActiveReserved = ISNULL((
            SELECT SUM(r.QuantityReserved)
            FROM dbo.INVENTORY_RESERVATIONS r WITH (UPDLOCK, HOLDLOCK)
            WHERE r.RequisitionDetailID = @DetailID AND r.Status = N'Active'
        ), 0);

        IF @ActiveReserved < @Quantity OR @Reserved < @Quantity OR @OnHand < @Quantity
            THROW 50405, 'The reserved stock for a delivery item is no longer available. Correct the record and try again.', 1;

        UPDATE dbo.INVENTORY
        SET QuantityOnHand = QuantityOnHand - @Quantity,
            QuantityReserved = QuantityReserved - @Quantity,
            LastUpdated = SYSDATETIME()
        WHERE ItemID = @ItemID;

        SELECT @OnHand = QuantityOnHand FROM dbo.INVENTORY WHERE ItemID = @ItemID;

        INSERT INTO dbo.INVENTORY_LOGS
        (
            ItemID, UserID, TransactionType, QuantityChange, PreviousQuantity, NewQuantity,
            ReferenceType, ReferenceID, Remarks, TransactionDate
        )
        VALUES
        (
            @ItemID, @ActorUserID, N'Stock Out', -@Quantity, @OnHand + @Quantity, @OnHand,
            N'DELIVERY', @DeliveryID,
            CONCAT(N'Items issued and delivered for ', @RFCode, N' (', @ARCode, N').'),
            SYSDATETIME()
        );

        /* Consume Active reservations FIFO for the exact quantity in this AR. */
        SET @RemainingToConsume = @Quantity;
        DECLARE res_fifo CURSOR LOCAL FAST_FORWARD FOR
            SELECT r.ReservationID, r.QuantityReserved
            FROM dbo.INVENTORY_RESERVATIONS r WITH (UPDLOCK, HOLDLOCK)
            WHERE r.RequisitionDetailID = @DetailID AND r.Status = N'Active'
            ORDER BY r.ReservationID ASC;

        OPEN res_fifo;
        FETCH NEXT FROM res_fifo INTO @ResID, @ResQty;

        WHILE @@FETCH_STATUS = 0 AND @RemainingToConsume > 0
        BEGIN
            IF @RemainingToConsume >= @ResQty
            BEGIN
                UPDATE dbo.INVENTORY_RESERVATIONS
                SET Status = N'Fulfilled'
                WHERE ReservationID = @ResID;

                SET @RemainingToConsume = @RemainingToConsume - @ResQty;
            END
            ELSE
            BEGIN
                /* Split the partial reservation cleanly while honoring CK_RESERVATIONS_Quantity (> 0). */
                SET @Take = @RemainingToConsume;

                UPDATE dbo.INVENTORY_RESERVATIONS
                SET QuantityReserved = @ResQty - @Take
                WHERE ReservationID = @ResID;

                INSERT INTO dbo.INVENTORY_RESERVATIONS (RequisitionDetailID, QuantityReserved, ReservationDate, Status)
                VALUES (@DetailID, @Take, SYSDATETIME(), N'Fulfilled');

                SET @RemainingToConsume = 0;
            END;

            FETCH NEXT FROM res_fifo INTO @ResID, @ResQty;
        END;

        CLOSE res_fifo;
        DEALLOCATE res_fifo;

        FETCH NEXT FROM delivery_items INTO @ItemID, @DetailID, @Quantity;
    END;

    CLOSE delivery_items;
    DEALLOCATE delivery_items;

    UPDATE dbo.DELIVERIES
    SET Status = N'Completed',
        SignedByUserID = @ActorUserID,
        SignedDate = SYSDATETIME(),
        ESignatureData = @Signature
    WHERE DeliveryID = @DeliveryID;

    INSERT INTO dbo.DELIVERY_SIGNATURE_HISTORY (DeliveryID, Stage, UserID, SignatureData, SignedAt)
    VALUES (@DeliveryID, 'Received', @ActorUserID, @Signature, SYSDATETIME());

    /* Update each touched detail status accurately based on cumulative Completed deliveries. */
    UPDATE rd
    SET rd.Status = CASE
        WHEN ISNULL(doneAr.DoneQty, 0) >= ISNULL(rd.QuantityApproved, rd.QuantityRequested)
            THEN N'Fulfilled'
        ELSE N'Partially Fulfilled'
    END
    FROM dbo.REQUISITION_DETAILS rd
    INNER JOIN dbo.DELIVERY_ITEMS di ON di.RequisitionDetailID = rd.RequisitionDetailID
    OUTER APPLY
    (
        SELECT SUM(di2.Quantity) AS DoneQty
        FROM dbo.DELIVERY_ITEMS di2
        INNER JOIN dbo.DELIVERIES d2 ON d2.DeliveryID = di2.DeliveryID
        WHERE d2.RequisitionID = rd.RequisitionID
          AND d2.Status = N'Completed'
          AND di2.ItemID = rd.ItemID
    ) doneAr
    WHERE di.DeliveryID = @DeliveryID;

    DECLARE @AllDetailsFulfilled BIT = CASE
        WHEN NOT EXISTS (
            SELECT 1
            FROM dbo.REQUISITION_DETAILS rd
            WHERE rd.RequisitionID = @RequisitionID
              AND rd.Status NOT IN (N'Fulfilled', N'Cancelled', N'Rejected')
        ) THEN 1 ELSE 0 END;

    IF @AllDetailsFulfilled = 1
    BEGIN
        UPDATE dbo.REQUISITIONS
        SET Status = N'Fulfilled'
        WHERE RequisitionID = @RequisitionID;

        INSERT INTO dbo.NOTIFICATIONS
        (
            RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt
        )
        VALUES
        (
            @RequestorUserID, 'REQUISITION_FULFILLED', 'Requisition fulfilled',
            CONCAT(@RFCode, ': All requested items have been delivered and your requisition is now fulfilled.'),
            'REQUISITION', @RequisitionID, 0, SYSDATETIME()
        );
    END
    ELSE
    BEGIN
        INSERT INTO dbo.NOTIFICATIONS
        (
            RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt
        )
        VALUES
        (
            @RequestorUserID, 'DELIVERY_COMPLETED', 'Partial split delivery completed',
            CONCAT(@ARCode, ' for ', @RFCode, ' was completed. Remaining shortage items stay tracked until delivered.'),
            'DELIVERY', @DeliveryID, 0, SYSDATETIME()
        );
    END;

    /* Notify Delivery managers / issuer */
    INSERT INTO dbo.NOTIFICATIONS
    (
        RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt
    )
    SELECT DISTINCT
        targets.UserID,
        'DELIVERY_COMPLETED',
        'Acknowledgement receipt completed',
        CONCAT(ISNULL(@ARCode, CONCAT('AR #', @DeliveryID)), ' for ', @RFCode, ' was signed and completed.'),
        'DELIVERY',
        @DeliveryID,
        0,
        SYSDATETIME()
    FROM
    (
        SELECT u.UserID
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.IsActive = 1 AND p.PermissionCode = N'delivery.manage'
        UNION
        SELECT @IssuedByUserID WHERE @IssuedByUserID IS NOT NULL
    ) targets
    WHERE targets.UserID <> @ActorUserID;

    INSERT INTO dbo.USER_AUDIT_LOGS (ActorUserID, TargetUserID, ActionType, Description)
    VALUES
    (
        @ActorUserID,
        @RequestorUserID,
        'DELIVERY_COMPLETED',
        CONCAT(
            @ARCode, ' signed electronically for ', @RFCode,
            CASE WHEN @AllDetailsFulfilled = 1 THEN ' (requisition fulfilled).' ELSE ' (partial split delivery).' END
        )
    );

    COMMIT TRANSACTION;
END;
GO

/* Allow PO rejection auto-return ONLY when no delivery/fulfillment/stock intake has occurred yet. */
CREATE OR ALTER TRIGGER dbo.trg_REQUISITION_DETAILS_AllocatedReadyNotify
ON dbo.REQUISITION_DETAILS
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO dbo.NOTIFICATIONS (RecipientUserID, NotificationType, Title, Message, RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
    SELECT DISTINCT u.UserID, N'REQUISITION_ALLOCATED', N'Requisition ready for delivery',
           CONCAT(
               dbo.fn_FormatRequisitionCode(r.RequisitionID),
               CASE
                   WHEN EXISTS (
                       SELECT 1 FROM dbo.REQUISITION_DETAILS x
                       WHERE x.RequisitionID = r.RequisitionID
                         AND x.Status IN (N'Pending', N'Partially Fulfilled')
                   )
                       THEN N' has ready allocated items for split delivery. Generate the acknowledgement receipt in the Delivery module.'
                   ELSE N' items are allocated. Generate the acknowledgement receipt in the Delivery module.'
               END
           ),
           N'REQUISITION', r.RequisitionID, 0, SYSDATETIME()
    FROM inserted i
    INNER JOIN deleted d ON d.RequisitionDetailID = i.RequisitionDetailID
    INNER JOIN dbo.REQUISITIONS r ON r.RequisitionID = i.RequisitionID
    INNER JOIN dbo.USERS u
        ON u.IsActive = 1
       AND u.UserID <> r.RequestorUserID
       AND EXISTS (
            SELECT 1
            FROM dbo.ROLES ro
            INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = ro.RoleID
            INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
            WHERE ro.RoleID = u.RoleID
              AND ro.IsActive = 1
              AND p.PermissionCode = N'delivery.manage'
       )
    WHERE i.Status IN (N'Approved', N'Partially Fulfilled')
      AND r.Status = N'Approved'
      AND (
          ISNULL((SELECT SUM(ir.QuantityReserved) FROM dbo.INVENTORY_RESERVATIONS ir WHERE ir.RequisitionDetailID = i.RequisitionDetailID AND ir.Status = N'Active'), 0)
          - ISNULL((SELECT SUM(di.Quantity) FROM dbo.DELIVERY_ITEMS di INNER JOIN dbo.DELIVERIES dy ON dy.DeliveryID = di.DeliveryID WHERE dy.RequisitionID = r.RequisitionID AND dy.Status IN (N'Generated', N'Issued') AND di.ItemID = i.ItemID), 0)
      ) > 0
      AND NOT EXISTS (
            SELECT 1 FROM dbo.NOTIFICATIONS n
            WHERE n.RecipientUserID = u.UserID
              AND n.NotificationType = N'REQUISITION_ALLOCATED'
              AND n.RelatedEntityType = N'REQUISITION'
              AND n.RelatedEntityID = r.RequisitionID
              AND n.IsRead = 0
      );
END;
GO

/* ============================================================================
   5. RECEIVING SUPPLIER DELIVERY CHECKS & RETURN SLIP / REPLACEMENT ACCESS
   ============================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Receiving_GetDeliveryCheckData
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

    /* Result set 1: Dispatched Purchase Orders with outstanding quantities */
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
        v.ExpectedDate
    FROM dbo.vw_PurchasingWorkspacePO v
    WHERE v.Status IN (N'Sent to Supplier', N'Partially Delivered')
      AND v.OutstandingQuantity > 0
    ORDER BY v.POID DESC;

    /* Result set 2: Supplier delivery checks & inspection history */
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
        v.Status AS POStatus
    FROM dbo.DELIVERY_RECEIPTS dr
    LEFT JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    LEFT JOIN dbo.DELIVERY_RECEIPT_DETAILS d ON d.DRID = dr.DRID
    LEFT JOIN dbo.RECEIVING_MEMOS rm ON rm.DRID = dr.DRID
    LEFT JOIN dbo.vw_PurchasingWorkspacePO v ON v.POID = dr.POID
    ORDER BY dr.DRID DESC;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Purchasing_GetCheckedDRQueue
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
        dr.DRID,
        dr.POID,
        tr.SupplierDRNumber,
        pr.RepFID,
        dd.ItemID,
        i.ItemCode,
        i.ItemName,
        dd.QuantityAccepted,
        dr.DeliveryDate,
        dr.Notes
    FROM dbo.DELIVERY_RECEIPTS dr
    INNER JOIN dbo.PURCHASING_DR_TRACKING tr ON tr.DRID = dr.DRID
    INNER JOIN dbo.DELIVERY_RECEIPT_DETAILS dd ON dd.DRID = dr.DRID
    INNER JOIN dbo.PURCHASE_ORDERS po ON po.POID = dr.POID
    INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
    INNER JOIN dbo.REPLENISHMENT_REQUESTS rr
        ON rr.RepFID = pr.RepFID AND rr.Status = 'Pending'
    INNER JOIN dbo.ITEMS i ON i.ItemID = dd.ItemID
    WHERE dd.QuantityAccepted > 0
      AND dr.Status <> 'Rejected'
      AND po.Status IN ('Sent to Supplier', 'Partially Delivered')
      AND NOT EXISTS (SELECT 1 FROM dbo.RECEIVING_MEMOS rm WHERE rm.DRID = dr.DRID)
    ORDER BY dr.DeliveryDate, dr.DRID;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Purchasing_GetPurchaseOrderPrint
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
          AND p.PermissionCode IN (N'purchasing.view', N'purchasing.manage', N'receiving.view', N'receiving.manage')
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
        LTRIM(RTRIM(CONCAT(s.ContactPersonFirstName, ' ', ISNULL(s.ContactPersonMiddleName + ' ', ''), s.ContactPersonLastName))) AS SupplierContact,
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
        (SELECT SettingValue FROM dbo.SYSTEM_SETTINGS WHERE SettingKey = 'SalonTagline') AS SalonTagline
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
        WHERE dr.POID = po.POID AND rm.InventoryUpdated = 1
    ) m
    WHERE po.POID = @POID;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Purchasing_GetReturnSlip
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
          AND p.PermissionCode IN (N'purchasing.view', N'purchasing.manage', N'receiving.view', N'receiving.manage')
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
        LTRIM(RTRIM(CONCAT(s.ContactPersonFirstName, ' ', ISNULL(s.ContactPersonMiddleName + ' ', ''), s.ContactPersonLastName))) AS SupplierContact,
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
        dd.Remarks
    FROM dbo.DELIVERY_RECEIPT_DETAILS dd
    INNER JOIN dbo.ITEMS i ON i.ItemID = dd.ItemID
    WHERE dd.DRID = @DRID
    ORDER BY dd.DRDetailID;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Purchasing_BeginEmailLog
    @ActorUserID INT,
    @POID INT,
    @EmailType VARCHAR(30) = 'PURCHASE_ORDER',
    @FollowupID INT = NULL,
    @Subject NVARCHAR(300) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND (
              p.PermissionCode IN (N'purchasing.manage', N'requisitions.approve')
              OR (@EmailType = N'REPLACEMENT_REQUEST' AND p.PermissionCode = N'receiving.manage')
          )
    )
        THROW 50550, 'You do not have permission to send supplier emails.', 1;

    DECLARE @POStatus VARCHAR(30), @SupplierName NVARCHAR(200), @RecipientEmail NVARCHAR(255);
    SELECT
        @POStatus = po.Status,
        @SupplierName = s.SupplierName,
        @RecipientEmail = LTRIM(RTRIM(ISNULL(s.Email, N'')))
    FROM dbo.PURCHASE_ORDERS po
    INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = po.SupplierID
    WHERE po.POID = @POID;

    IF @POStatus IS NULL
        THROW 50551, 'The purchase order could not be found.', 1;

    IF @EmailType = 'PURCHASE_ORDER' AND @POStatus IN ('Pending Approval', 'Rejected', 'Cancelled')
        THROW 50552, 'Only approved purchase orders can be emailed to the supplier.', 1;

    IF @RecipientEmail = N''
        THROW 50553, 'This supplier has no email address on file. Update the supplier record under Suppliers first.', 1;

    IF @RecipientEmail NOT LIKE N'%_@_%._%'
       OR CHARINDEX(N' ', @RecipientEmail) > 0
       OR CHARINDEX(N'@', @RecipientEmail, CHARINDEX(N'@', @RecipientEmail) + 1) > 0
        THROW 50554, 'The supplier email address on file is not valid. Please update it under Suppliers first.', 1;

    DECLARE @FinalSubject NVARCHAR(300) =
        ISNULL(NULLIF(LTRIM(RTRIM(@Subject)), N''),
               CONCAT(N'Purchase Order PO-', RIGHT('0000' + CAST(@POID AS VARCHAR(10)), 4)));

    INSERT INTO dbo.EMAIL_LOGS
    (
        POID, EmailType, FollowupID, RecipientEmail, Subject, EmailStatus, TriggeredByUserID, CreatedAt
    )
    VALUES
    (
        @POID,
        LEFT(ISNULL(NULLIF(@EmailType, ''), 'PURCHASE_ORDER'), 30),
        @FollowupID,
        @RecipientEmail,
        LEFT(@FinalSubject, 300),
        'Pending',
        @ActorUserID,
        SYSDATETIME()
    );

    DECLARE @EmailLogID BIGINT = SCOPE_IDENTITY();

    SELECT
        @EmailLogID AS EmailLogID,
        @POID AS POID,
        @SupplierName AS SupplierName,
        @RecipientEmail AS RecipientEmail,
        @POStatus AS POStatus,
        'Pending' AS EmailStatus;
END;
GO

/* Allow receiving.manage to execute RecordDR & ReplacementSent cleanly alongside purchasing.manage. */
CREATE OR ALTER PROCEDURE dbo.usp_PurchasingWorkspace_Action
    @ActorUserID INT,
    @Action VARCHAR(30),
    @Payload NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF ISJSON(@Payload) <> 1
        THROW 50500, 'Invalid purchasing request.', 1;

    DECLARE @Manage BIT = 0;
    DECLARE @Approve BIT = 0;
    DECLARE @Admin BIT = 0;

    SELECT
        @Manage = MAX(CASE WHEN p.PermissionCode = N'purchasing.manage' THEN 1 ELSE 0 END),
        @Approve = MAX(CASE WHEN p.PermissionCode = N'requisitions.approve' THEN 1 ELSE 0 END),
        @Admin = MAX(CASE WHEN p.PermissionCode = N'settings.manage' THEN 1 ELSE 0 END)
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r
        ON r.RoleID = u.RoleID
       AND r.IsActive = 1
    INNER JOIN dbo.ROLE_PERMISSIONS rp
        ON rp.RoleID = u.RoleID
    INNER JOIN dbo.PERMISSIONS p
        ON p.PermissionID = rp.PermissionID
    WHERE u.UserID = @ActorUserID
      AND u.IsActive = 1;

    SET @Manage = ISNULL(@Manage, 0);
    SET @Approve = ISNULL(@Approve, 0);
    SET @Admin = ISNULL(@Admin, 0);

    IF @Action IN ('ApprovePO', 'RejectPO')
    BEGIN
        IF @Approve = 0
            THROW 50501,
                'Approval permission is required to decide a PO.',
                1;
    END
    ELSE IF @Action = 'SetBudget'
    BEGIN
        IF @Admin = 0
            THROW 50501,
                'Settings management permission is required to configure the budget.',
                1;
    END
    ELSE IF @Action IN ('RecordDR', 'ReplacementSent')
    BEGIN
        IF @Manage = 0
           AND NOT EXISTS (
               SELECT 1
               FROM dbo.USERS u
               INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
               INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
               INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
               WHERE u.UserID = @ActorUserID
                 AND u.IsActive = 1
                 AND p.PermissionCode = N'receiving.manage'
           )
            THROW 50501, 'Receiving or Purchasing management permission is required.', 1;
    END
    ELSE IF @Manage = 0
        THROW 50501,
            'Purchasing management permission is required.',
            1;

    DECLARE
        @PRID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.prID')),
        @RepFID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.repFID')),
        @POID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.poID')),
        @SupplierID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.supplierID')),
        @FollowupID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.followupID')),
        @DRID INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.drID')),
        @Year INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.year')),
        @ExpectedDate DATE =
            TRY_CONVERT(DATE, JSON_VALUE(@Payload, '$.expectedDate')),
        @PriceRaw DECIMAL(20,6) =
            TRY_CONVERT(DECIMAL(20,6), JSON_VALUE(@Payload, '$.price')),
        @AmountRaw DECIMAL(20,6) =
            TRY_CONVERT(DECIMAL(20,6), JSON_VALUE(@Payload, '$.amount')),
        @Delivered INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.delivered')),
        @Accepted INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.accepted')),
        @Rejected INT =
            TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.rejected'));

    DECLARE @NotesInput NVARCHAR(4000) =
        NULLIF(LTRIM(RTRIM(JSON_VALUE(@Payload, '$.notes'))), '');

    DECLARE @DRInput NVARCHAR(4000) =
        NULLIF(LTRIM(RTRIM(JSON_VALUE(@Payload, '$.drNumber'))), '');

    IF LEN(@NotesInput) > 1000
        THROW 50500,
            'Notes must be 1000 characters or fewer.',
            1;

    IF LEN(@DRInput) > 100
        THROW 50500,
            'The supplier DR number must be 100 characters or fewer.',
            1;

    DECLARE @Notes NVARCHAR(1000) = @NotesInput;
    DECLARE @DRNumber NVARCHAR(100) = @DRInput;

    DECLARE
        @ResultID INT,
        @Message NVARCHAR(300) = N'Purchasing action completed.',
        @LockResult INT,
        @Status VARCHAR(30),
        @ItemID INT,
        @Needed INT,
        @Received INT,
        @Remaining INT,
        @Outstanding INT,
        @QuotationID INT,
        @WinnerID INT,
        @Price DECIMAL(10,2),
        @Total DECIMAL(12,2),
        @Budget DECIMAL(14,2),
        @Committed DECIMAL(14,2);

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC @LockResult = sys.sp_getapplock
            @Resource = N'PurchasingWorkspace',
            @LockMode = 'Exclusive',
            @LockOwner = 'Transaction',
            @LockTimeout = 10000;

        IF @LockResult < 0
            THROW 50502,
                'Purchasing is busy. Please try again.',
                1;

        DECLARE @DemandRepFID INT = @RepFID;

        IF @Action IN
        (
            'SaveQuotation',
            'Recommend',
            'CreatePO',
            'RevisePR'
        )
        BEGIN
            SELECT @DemandRepFID = RepFID
            FROM dbo.PURCHASE_REQUESTS
            WHERE PRID = @PRID;
        END;

        IF @Action IN
        (
            'CreatePR',
            'SaveQuotation',
            'Recommend',
            'CreatePO',
            'RevisePR'
        )
        AND EXISTS
        (
            SELECT 1
            FROM dbo.REPLENISHMENT_REQUESTS rr
            INNER JOIN dbo.REQUISITIONS rq
                ON rq.RequisitionID = rr.OriginRequisitionID
            WHERE rr.RepFID = @DemandRepFID
              AND rq.Status = 'Cancelled'
        )
            THROW 50630,
                'The originating requisition was cancelled. Refresh Purchasing before continuing.',
                1;

        /* CREATE PR */

        IF @Action = 'CreatePR'
        BEGIN
            SELECT
                @Needed = QuantityNeeded,
                @Received = QuantityReceived,
                @Status = Status
            FROM dbo.REPLENISHMENT_REQUESTS WITH (UPDLOCK, HOLDLOCK)
            WHERE RepFID = @RepFID;

            IF @Status IS NULL
               OR @Status <> 'Pending'
               OR @Needed <= @Received
                THROW 50503,
                    'Select a pending replenishment with an outstanding quantity.',
                    1;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_REQUESTS
                WHERE RepFID = @RepFID
            )
                THROW 50504,
                    'This replenishment already has a Purchase Request.',
                    1;

            INSERT INTO dbo.PURCHASE_REQUESTS
            (
                RepFID,
                CreatedByUserID,
                Status
            )
            VALUES
            (
                @RepFID,
                @ActorUserID,
                'Open'
            );

            SET @ResultID = SCOPE_IDENTITY();

            SET @Message =
                N'Purchase Request created. Replenishment remains pending for receiving.';
        END

        /* SAVE QUOTATION */

        ELSE IF @Action = 'SaveQuotation'
        BEGIN
            IF @PriceRaw IS NULL
               OR @PriceRaw < 0
               OR @PriceRaw > 99999999.99
               OR @PriceRaw <> ROUND(@PriceRaw, 2)
                THROW 50505,
                    'Enter a valid unit price with at most two decimal places.',
                    1;

            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_REQUESTS WITH (UPDLOCK, HOLDLOCK)
                WHERE PRID = @PRID
                  AND Status IN ('Open', 'Pending Approval')
            )
                THROW 50506,
                    'This PR is not open for quotations.',
                    1;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_ORDERS po
                WHERE po.Status NOT IN ('Rejected', 'Cancelled')
                  AND
                  (
                      po.PRID = @PRID
                      OR EXISTS
                      (
                          SELECT 1
                          FROM dbo.PO_PR_Mapping m
                          WHERE m.POID = po.POID
                            AND m.PRID = @PRID
                      )
                  )
            )
                THROW 50507,
                    'Quotations cannot change while this PR has an active PO.',
                    1;

            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.SUPPLIERS
                WHERE SupplierID = @SupplierID
                  AND IsActive = 1
            )
                THROW 50508,
                    'Select an active supplier.',
                    1;

            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
                  AND SupplierID = @SupplierID
            )
            AND
            (
                SELECT COUNT(*)
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) >= 3
                THROW 50509,
                    'Only three supplier quotations are allowed per PR.',
                    1;

            SET @Price = CONVERT(DECIMAL(10,2), @PriceRaw);

            UPDATE dbo.SUPPLIER_QUOTATIONS
            SET IsRecommended = 0
            WHERE PRID = @PRID;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
                  AND SupplierID = @SupplierID
            )
            BEGIN
                UPDATE dbo.SUPPLIER_QUOTATIONS
                SET
                    QuotedPrice = @Price,
                    DateQuoted = SYSDATETIME()
                WHERE PRID = @PRID
                  AND SupplierID = @SupplierID;
            END
            ELSE
            BEGIN
                INSERT INTO dbo.SUPPLIER_QUOTATIONS
                (
                    PRID,
                    SupplierID,
                    QuotedPrice,
                    IsRecommended
                )
                VALUES
                (
                    @PRID,
                    @SupplierID,
                    @Price,
                    0
                );
            END;

            IF
            (
                SELECT COUNT(*)
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) = 1
            BEGIN
                UPDATE q
                SET IsRecommended = 1
                FROM dbo.SUPPLIER_QUOTATIONS q
                INNER JOIN dbo.SUPPLIERS s
                    ON s.SupplierID = q.SupplierID
                   AND s.IsActive = 1
                WHERE q.PRID = @PRID;

                SET @Message =
                    N'Quotation saved. The only active supplier is recommended automatically.';
            END
            ELSE
            BEGIN
                SET @Message =
                    N'Quotation saved. Compare again before creating a PO.';
            END;
        END

        /* COMPARE AND RECOMMEND */

        ELSE IF @Action = 'Recommend'
        BEGIN
            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_REQUESTS WITH (UPDLOCK, HOLDLOCK)
                WHERE PRID = @PRID
                  AND Status = 'Open'
            )
                THROW 50506,
                    'Select an open PR for comparison.',
                    1;

            IF
            (
                SELECT COUNT(*)
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) NOT BETWEEN 1 AND 3
                THROW 50509,
                    'Please select a supplier first and save one to three quotations.',
                    1;

            SELECT TOP (1)
                @QuotationID = q.QuotationID
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s
                ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID
              AND s.IsActive = 1
            ORDER BY
                q.QuotedPrice,
                q.QuotationID;

            IF @QuotationID IS NULL
                THROW 50508,
                    'No quotation from an active supplier is available.',
                    1;

            UPDATE dbo.SUPPLIER_QUOTATIONS
            SET IsRecommended = 0
            WHERE PRID = @PRID;

            UPDATE dbo.SUPPLIER_QUOTATIONS
            SET IsRecommended = 1
            WHERE QuotationID = @QuotationID;

            SET @ResultID = @QuotationID;

            SET @Message =
                N'Lowest-priced active supplier recommended.';
        END

        /* CREATE PO */

        ELSE IF @Action = 'CreatePO'
        BEGIN
            SELECT @RepFID = RepFID
            FROM dbo.PURCHASE_REQUESTS WITH (UPDLOCK, HOLDLOCK)
            WHERE PRID = @PRID
              AND Status = 'Open';

            IF @RepFID IS NULL
                THROW 50506,
                    'Select an open Purchase Request.',
                    1;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_ORDERS po
                WHERE po.Status NOT IN ('Rejected', 'Cancelled')
                  AND
                  (
                      po.PRID = @PRID
                      OR EXISTS
                      (
                          SELECT 1
                          FROM dbo.PO_PR_Mapping m
                          WHERE m.POID = po.POID
                            AND m.PRID = @PRID
                      )
                  )
            )
                THROW 50507,
                    'This PR already has an active PO.',
                    1;

            SELECT
                @Needed = QuantityNeeded,
                @Received = QuantityReceived,
                @Status = Status
            FROM dbo.REPLENISHMENT_REQUESTS WITH (UPDLOCK, HOLDLOCK)
            WHERE RepFID = @RepFID;

            SET @Remaining = @Needed - @Received;

            IF @Status <> 'Pending'
               OR @Remaining IS NULL
               OR @Remaining <= 0
                THROW 50503,
                    'This replenishment no longer needs purchasing.',
                    1;

            IF
            (
                SELECT COUNT(*)
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) NOT BETWEEN 1 AND 3
                THROW 50509,
                    'Please select a supplier first and save one to three quotations.',
                    1;

            SELECT TOP (1)
                @WinnerID = q.QuotationID
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s
                ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID
              AND s.IsActive = 1
            ORDER BY
                q.QuotedPrice,
                q.QuotationID;

            IF @WinnerID IS NULL
                THROW 50508,
                    'Please select an active supplier and save its quotation first.',
                    1;

            IF
            (
                SELECT COUNT(*)
                FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) = 1
            BEGIN
                UPDATE dbo.SUPPLIER_QUOTATIONS
                SET IsRecommended = 1
                WHERE PRID = @PRID
                  AND QuotationID = @WinnerID;
            END;

            SELECT
                @QuotationID = q.QuotationID,
                @SupplierID = q.SupplierID,
                @Price = q.QuotedPrice
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s
                ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID
              AND q.IsRecommended = 1
              AND s.IsActive = 1;

            IF @QuotationID IS NULL
               OR @QuotationID <> @WinnerID
                THROW 50511,
                    'Compare quotations again before creating the PO.',
                    1;

            IF @ExpectedDate IS NULL
               OR @ExpectedDate < CAST(SYSDATETIME() AS DATE)
                THROW 50510,
                    'Choose an expected delivery date of today or later.',
                    1;

            IF CONVERT(DECIMAL(20,2), @Remaining) * @Price
               > 9999999999.99
                THROW 50512,
                    'The PO amount exceeds the supported amount.',
                    1;

            SET @Total = @Remaining * @Price;
            SET @Year = YEAR(SYSDATETIME());

            SELECT @Budget = BudgetAmount
            FROM dbo.PURCHASE_BUDGETS WITH (UPDLOCK, HOLDLOCK)
            WHERE BudgetYear = @Year
              AND IsActive = 1;

            SELECT @Committed = ISNULL(SUM(TotalAmount), 0)
            FROM dbo.PURCHASE_ORDERS WITH (UPDLOCK, HOLDLOCK)
            WHERE YEAR(DateIssued) = @Year
              AND Status IN
              (
                  'Approved',
                  'Sent to Supplier',
                  'Partially Delivered',
                  'Delivered'
              );

            IF @Budget IS NULL
               OR @Committed + @Total > @Budget
                THROW 50513,
                    'Configure a sufficient annual budget first.',
                    1;

            INSERT INTO dbo.PURCHASE_ORDERS
            (
                PRID,
                SupplierID,
                QuantityOrdered,
                UnitPrice,
                TotalAmount,
                Status
            )
            VALUES
            (
                @PRID,
                @SupplierID,
                @Remaining,
                @Price,
                @Total,
                'Pending Approval'
            );

            SET @POID = SCOPE_IDENTITY();
            SET @ResultID = @POID;

            INSERT INTO dbo.PO_PR_Mapping
            (
                POID,
                PRID
            )
            VALUES
            (
                @POID,
                @PRID
            );

            INSERT INTO dbo.PURCHASING_PO_TRACKING
            (
                POID,
                ExpectedDate,
                ReceivedBeforeOrder
            )
            VALUES
            (
                @POID,
                @ExpectedDate,
                @Received
            );

            UPDATE dbo.PURCHASE_REQUESTS
            SET Status = 'Pending Approval'
            WHERE PRID = @PRID;

            SET @Message =
                N'PO created for the remaining quantity and awaiting approval.';
        END

        /* SET BUDGET */

        ELSE IF @Action = 'SetBudget'
        BEGIN
            IF @Year IS NULL
               OR @Year NOT BETWEEN 2000 AND 2100
               OR @AmountRaw IS NULL
               OR @AmountRaw < 0
               OR @AmountRaw > 999999999999.99
               OR @AmountRaw <> ROUND(@AmountRaw, 2)
                THROW 50514,
                    'Enter a valid budget year and amount.',
                    1;

            DECLARE @BudgetInput DECIMAL(14,2) =
                CONVERT(DECIMAL(14,2), @AmountRaw);

            EXEC dbo.usp_Purchasing_SetBudget
                @Year,
                @BudgetInput,
                @ActorUserID;

            SET @Message = N'Annual budget saved.';
        END

        /* APPROVE PO */

        ELSE IF @Action = 'ApprovePO'
        BEGIN
            EXEC dbo.usp_Purchasing_ApprovePO
                @POID,
                @ActorUserID;

            SET @Message = N'PO approved.';
        END

        /* REJECT PO (WITH MAKER-CHECKER GUARD) */

        ELSE IF @Action = 'RejectPO'
        BEGIN
            IF @Notes IS NULL
                THROW 50515,
                    'A rejection reason is required.',
                    1;

            DECLARE @RejectPOCreatorID INT = COALESCE(
                (
                    SELECT TOP (1) ds.SignerUserID
                    FROM dbo.DOCUMENT_SIGNATURES ds
                    WHERE ds.DocumentType = 'PURCHASE_ORDER'
                      AND ds.DocumentID = @POID
                      AND ds.Stage = 'Requested'
                      AND ds.IsActive = 1
                    ORDER BY ds.SignatureID DESC
                ),
                (
                    SELECT pr.CreatedByUserID
                    FROM dbo.PURCHASE_ORDERS po
                    INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.PRID = po.PRID
                    WHERE po.POID = @POID
                )
            );

            IF @RejectPOCreatorID = @ActorUserID
                THROW 50527,
                    'You cannot reject your own purchase order. Another authorized approver must review it.',
                    1;

            UPDATE dbo.PURCHASE_ORDERS
            SET Status = 'Rejected'
            WHERE POID = @POID
              AND Status = 'Pending Approval';

            IF @@ROWCOUNT <> 1
                THROW 50516,
                    'Only a pending PO can be rejected.',
                    1;

            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASING_PO_TRACKING
                WHERE POID = @POID
            )
            BEGIN
                INSERT INTO dbo.PURCHASING_PO_TRACKING (POID)
                VALUES (@POID);
            END;

            UPDATE dbo.PURCHASING_PO_TRACKING
            SET DecisionReason = @Notes
            WHERE POID = @POID;

            UPDATE dbo.PURCHASE_REQUESTS
            SET Status = 'Rejected'
            WHERE PRID =
            (
                SELECT PRID
                FROM dbo.PURCHASE_ORDERS
                WHERE POID = @POID
            )
            OR PRID IN
            (
                SELECT PRID
                FROM dbo.PO_PR_Mapping
                WHERE POID = @POID
            );

            INSERT INTO dbo.NOTIFICATIONS
            (
                RecipientUserID,
                NotificationType,
                Title,
                Message,
                RelatedEntityType,
                RelatedEntityID,
                IsRead,
                CreatedAt
            )
            SELECT DISTINCT
                pr.CreatedByUserID,
                'PO_REJECTED',
                'Purchase order rejected',
                @Notes,
                'PURCHASE_ORDER',
                @POID,
                0,
                SYSDATETIME()
            FROM dbo.PURCHASE_REQUESTS pr
            WHERE pr.PRID =
            (
                SELECT PRID
                FROM dbo.PURCHASE_ORDERS
                WHERE POID = @POID
            )
            OR pr.PRID IN
            (
                SELECT PRID
                FROM dbo.PO_PR_Mapping
                WHERE POID = @POID
            );

            SET @Message =
                N'PO rejected and Purchasing notified.';
        END

        /* REOPEN REJECTED PR */

        ELSE IF @Action = 'RevisePR'
        BEGIN
            IF EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASE_ORDERS po
                WHERE po.Status NOT IN ('Rejected', 'Cancelled')
                  AND
                  (
                      po.PRID = @PRID
                      OR EXISTS
                      (
                          SELECT 1
                          FROM dbo.PO_PR_Mapping m
                          WHERE m.POID = po.POID
                            AND m.PRID = @PRID
                      )
                  )
            )
                THROW 50517,
                    'A PR with an active PO cannot be reopened.',
                    1;

            UPDATE dbo.PURCHASE_REQUESTS
            SET Status = 'Open'
            WHERE PRID = @PRID
              AND Status = 'Rejected';

            IF @@ROWCOUNT <> 1
                THROW 50517,
                    'Only a rejected PR can be reopened.',
                    1;

            UPDATE dbo.SUPPLIER_QUOTATIONS
            SET IsRecommended = 0
            WHERE PRID = @PRID;

            SET @Message =
                N'PR reopened. Update quotations and compare again.';
        END

        /* MARK PO AS SENT TO SUPPLIER */

        ELSE IF @Action = 'DispatchPO'
        BEGIN
            UPDATE po
            SET Status = 'Sent to Supplier'
            FROM dbo.PURCHASE_ORDERS po
            INNER JOIN dbo.SUPPLIERS s
                ON s.SupplierID = po.SupplierID
            WHERE po.POID = @POID
              AND po.Status = 'Approved'
              AND s.IsActive = 1;

            IF @@ROWCOUNT <> 1
                THROW 50518,
                    'Only an approved PO for an active supplier can be dispatched.',
                    1;

            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASING_PO_TRACKING
                WHERE POID = @POID
            )
            BEGIN
                INSERT INTO dbo.PURCHASING_PO_TRACKING (POID)
                VALUES (@POID);
            END;

            UPDATE dbo.PURCHASING_PO_TRACKING
            SET DispatchedAt = SYSDATETIME()
            WHERE POID = @POID;

            SET @Message =
                N'Supplier dispatch recorded.';
        END

        /* RECORD DELIVERY CHECK OR REPLACEMENT DELIVERY */

        ELSE IF @Action = 'RecordDR'
        BEGIN
            SELECT
                @ItemID = ItemID,
                @Outstanding = OutstandingQuantity,
                @Status = Status
            FROM dbo.vw_PurchasingWorkspacePO
            WHERE POID = @POID;

            IF @Status IS NULL
               OR @Status NOT IN
               (
                   'Sent to Supplier',
                   'Partially Delivered'
               )
                THROW 50519,
                    'Select a dispatched PO with outstanding quantities.',
                    1;

            IF @DRNumber IS NULL
                THROW 50520,
                    'Enter the supplier DR number.',
                    1;

            IF @Delivered IS NULL
               OR @Accepted IS NULL
               OR @Rejected IS NULL
               OR @Delivered <= 0
               OR @Accepted < 0
               OR @Rejected < 0
               OR CONVERT(BIGINT, @Accepted) + @Rejected <> @Delivered
               OR @Accepted > @Outstanding
                THROW 50521,
                    'Check delivered, accepted, rejected, and outstanding quantities.',
                    1;

            IF @Rejected > 0 AND @Notes IS NULL
                THROW 50522,
                    'Describe the damaged or rejected items.',
                    1;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.PURCHASING_DR_TRACKING
                WHERE POID = @POID
                  AND SupplierDRNumber = @DRNumber
            )
                THROW 50523,
                    'That supplier DR is already recorded for this PO.',
                    1;

            INSERT INTO dbo.DELIVERY_RECEIPTS
            (
                POID,
                Status,
                Notes
            )
            VALUES
            (
                @POID,
                CASE
                    WHEN @Accepted = 0
                        THEN 'Rejected'
                    WHEN @Rejected > 0
                        THEN 'With Discrepancies'
                    ELSE 'Accepted'
                END,
                @Notes
            );

            SET @DRID = SCOPE_IDENTITY();
            SET @ResultID = @DRID;

            INSERT INTO dbo.DELIVERY_RECEIPT_DETAILS
            (
                DRID,
                ItemID,
                QuantityDelivered,
                QuantityAccepted,
                QuantityRejected,
                Remarks
            )
            VALUES
            (
                @DRID,
                @ItemID,
                @Delivered,
                @Accepted,
                @Rejected,
                LEFT(@Notes, 500)
            );

            INSERT INTO dbo.PURCHASING_DR_TRACKING
            (
                DRID,
                POID,
                SupplierDRNumber,
                RecordedByUserID
            )
            VALUES
            (
                @DRID,
                @POID,
                @DRNumber,
                @ActorUserID
            );

            INSERT INTO dbo.NOTIFICATIONS
            (
                RecipientUserID,
                NotificationType,
                Title,
                Message,
                RelatedEntityType,
                RelatedEntityID,
                IsRead,
                CreatedAt
            )
            SELECT DISTINCT
                u.UserID,
                'PURCHASE_DELIVERY',
                'Supplier delivery checked',
                CONCAT
                (
                    'PO #', @POID,
                    ', DR #', @DRID,
                    ': ', @Accepted,
                    ' accepted. Process this checked DR through Receiving.'
                ),
                'DELIVERY_RECEIPT',
                @DRID,
                0,
                SYSDATETIME()
            FROM dbo.USERS u
            INNER JOIN dbo.ROLE_PERMISSIONS rp
                ON rp.RoleID = u.RoleID
            INNER JOIN dbo.PERMISSIONS p
                ON p.PermissionID = rp.PermissionID
            WHERE u.IsActive = 1
              AND p.PermissionCode = 'receiving.manage'
              AND @Accepted > 0;

            SET @Message =
                N'DR recorded. Accepted items await checked-DR receiving.';
        END

        /* RECORD THAT A REPLACEMENT WAS REQUESTED */

        ELSE IF @Action = 'ReplacementSent'
        BEGIN
            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.DELIVERY_RECEIPT_DETAILS
                WHERE DRID = @DRID
                  AND QuantityRejected > 0
            )
                THROW 50524,
                    'This DR has no rejected items.',
                    1;

            UPDATE dbo.PURCHASING_DR_TRACKING
            SET ReplacementRequestedAt = SYSDATETIME()
            WHERE DRID = @DRID
              AND ReplacementRequestedAt IS NULL;

            IF @@ROWCOUNT <> 1
                THROW 50524,
                    'Replacement request already recorded or DR unavailable.',
                    1;

            SET @Message =
                N'Supplier replacement request recorded.';
        END

        /* RECORD THAT A FOLLOW-UP WAS SENT */

        ELSE IF @Action = 'FollowupSent'
        BEGIN
            UPDATE dbo.PURCHASING_FOLLOWUPS
            SET
                SentAt = SYSDATETIME(),
                SentByUserID = @ActorUserID
            WHERE FollowupID = @FollowupID
              AND SentAt IS NULL;

            IF @@ROWCOUNT <> 1
                THROW 50525,
                    'Follow-up already marked sent or unavailable.',
                    1;

            SET @Message =
                N'Follow-up marked sent.';
        END
        ELSE
        BEGIN
            ;THROW 50526,
                'Unknown purchasing action.',
                1;
        END;

        INSERT INTO dbo.USER_AUDIT_LOGS
        (
            ActorUserID,
            TargetUserID,
            ActionType,
            Description
        )
        VALUES
        (
            @ActorUserID,
            @ActorUserID,
            'PURCHASING_ACTION',
            CONCAT
            (
                @Action,
                '; PR=', @PRID,
                '; PO=', @POID,
                '; ', @Message
            )
        );

        COMMIT TRANSACTION;

        SELECT
            @ResultID AS ID,
            @Message AS Message;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_PurchasingWorkspace_ActionWithDeliveryReference
    @ActorUserID INT,
    @Action VARCHAR(30),
    @Payload NVARCHAR(MAX),
    @SuppressResultSelect BIT = 0,
    @OutID INT = NULL OUTPUT,
    @OutMessage NVARCHAR(300) = NULL OUTPUT,
    @OutDeliveryReference NVARCHAR(100) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @Action IS NULL OR @Action <> 'RecordDR'
    BEGIN
        EXEC dbo.usp_PurchasingWorkspace_ActionWithRemoval
            @ActorUserID = @ActorUserID,
            @Action = @Action,
            @Payload = @Payload;
        RETURN;
    END;

    IF @Payload IS NULL OR ISJSON(@Payload) <> 1
        THROW 50620, 'Invalid delivery request.', 1;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = r.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND r.IsActive = 1
          AND p.PermissionCode IN (N'receiving.manage', N'purchasing.manage')
    )
        THROW 50621, 'Receiving or Purchasing management permission is required.', 1;

    DECLARE @LockResult INT, @ReferenceNumber BIGINT, @NumberText NVARCHAR(20), @DeliveryReference NVARCHAR(100);
    DECLARE @Result TABLE (ID INT, Message NVARCHAR(300));

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC @LockResult = sys.sp_getapplock
            @Resource = N'PurchasingWorkspace',
            @LockMode = 'Exclusive',
            @LockOwner = 'Transaction',
            @LockTimeout = 10000;

        IF @LockResult < 0
            THROW 50622, 'Purchasing is busy. Please try again.', 1;

        WHILE 1 = 1
        BEGIN
            SELECT @ReferenceNumber = NEXT VALUE FOR dbo.PurchasingDeliveryReferenceSequence;
            SET @NumberText = CONVERT(NVARCHAR(20), @ReferenceNumber);
            SET @DeliveryReference =
                N'DR-'
                + CASE WHEN LEN(@NumberText) < 6 THEN REPLICATE(N'0', 6 - LEN(@NumberText)) ELSE N'' END
                + @NumberText;

            IF NOT EXISTS (SELECT 1 FROM dbo.PURCHASING_DR_TRACKING WHERE SupplierDRNumber = @DeliveryReference)
                BREAK;
        END;

        SET @Payload = JSON_MODIFY(@Payload, '$.drNumber', @DeliveryReference);

        INSERT INTO @Result (ID, Message)
        EXEC dbo.usp_PurchasingWorkspace_ActionWithRemoval
            @ActorUserID = @ActorUserID,
            @Action = @Action,
            @Payload = @Payload;

        IF NOT EXISTS (SELECT 1 FROM @Result)
            THROW 50623, 'The delivery operation returned no confirmation.', 1;

        SELECT TOP (1)
            @OutID = ID,
            @OutMessage = Message,
            @OutDeliveryReference = @DeliveryReference
        FROM @Result;

        COMMIT TRANSACTION;

        IF ISNULL(@SuppressResultSelect, 0) = 0
            SELECT ID, Message, @DeliveryReference AS DeliveryReference FROM @Result;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_PurchasingWorkspace_ActionWithFlowAlignment
    @ActorUserID INT,
    @Action VARCHAR(30),
    @Payload NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF ISJSON(@Payload) <> 1
        THROW 50500, 'Invalid purchasing request.', 1;

    DECLARE @Manage BIT = 0;
    DECLARE @Approve BIT = 0;

    IF EXISTS
    (
        SELECT 1
        FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = N'purchasing.manage'
    )
        SET @Manage = 1;

    SELECT
        @Approve = CASE
            WHEN r.RoleName IN (N'Admin', N'Manager') THEN 1 ELSE 0 END
    FROM dbo.USERS u
    INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID
    WHERE u.UserID = @ActorUserID
      AND u.IsActive = 1
      AND r.IsActive = 1;

    DECLARE
        @PRID INT = TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.prID')),
        @POID INT = TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.poID')),
        @RepFID INT,
        @SupplierID INT = TRY_CONVERT(INT, JSON_VALUE(@Payload, '$.supplierID')),
        @ExpectedDate DATE = TRY_CONVERT(DATE, JSON_VALUE(@Payload, '$.expectedDate')),
        @Needed INT,
        @Received INT,
        @Remaining INT,
        @Status VARCHAR(30),
        @QuotationID INT,
        @RecommendedID INT,
        @WinnerID INT,
        @Price DECIMAL(10,2),
        @Total DECIMAL(12,2),
        @Budget DECIMAL(14,2),
        @Committed DECIMAL(14,2),
        @Year INT,
        @Message NVARCHAR(300) = N'Purchasing action completed.',
        @ResultID INT,
        @RequisitionID INT,
        @DRID INT,
        @DeliveryReference NVARCHAR(100);

    DECLARE @Notes NVARCHAR(1000) =
        NULLIF(LTRIM(RTRIM(JSON_VALUE(@Payload, '$.notes'))), '');

    IF LEN(@Notes) > 1000
        THROW 50500, 'Notes must be 1000 characters or fewer.', 1;

    IF @Action = 'CreatePO'
    BEGIN
        IF @Manage = 0
            THROW 50501, 'Purchasing management permission is required.', 1;
    END
    ELSE IF @Action = 'RejectPO'
    BEGIN
        IF @Approve = 0
            THROW 50501, 'Only an Admin or Manager may decide a PO.', 1;
    END
    ELSE IF @Action = 'RecordDR'
    BEGIN
        IF @Manage = 0
           AND NOT EXISTS (
               SELECT 1
               FROM dbo.USERS u
               INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID AND r.IsActive = 1
               INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
               INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
               WHERE u.UserID = @ActorUserID
                 AND u.IsActive = 1
                 AND p.PermissionCode = N'receiving.manage'
           )
            THROW 50501, 'Receiving or Purchasing management permission is required.', 1;
    END;

    BEGIN TRY
        BEGIN TRANSACTION;

        IF @Action = 'CreatePO'
        BEGIN
            SELECT @RepFID = RepFID
            FROM dbo.PURCHASE_REQUESTS WITH (UPDLOCK, HOLDLOCK)
            WHERE PRID = @PRID AND Status = 'Open';

            IF @RepFID IS NULL
                THROW 50506, 'Select an open Purchase Request.', 1;

            IF EXISTS
            (
                SELECT 1 FROM dbo.PURCHASE_ORDERS po
                WHERE po.Status NOT IN ('Rejected', 'Cancelled')
                  AND
                  (
                      po.PRID = @PRID
                      OR EXISTS
                      (
                          SELECT 1 FROM dbo.PO_PR_Mapping m
                          WHERE m.POID = po.POID AND m.PRID = @PRID
                      )
                  )
            )
                THROW 50507, 'This PR already has an active PO.', 1;

            SELECT
                @Needed = QuantityNeeded,
                @Received = QuantityReceived,
                @Status = Status
            FROM dbo.REPLENISHMENT_REQUESTS WITH (UPDLOCK, HOLDLOCK)
            WHERE RepFID = @RepFID;

            SET @Remaining = @Needed - @Received;

            IF @Status <> 'Pending' OR @Remaining IS NULL OR @Remaining <= 0
                THROW 50503, 'This replenishment no longer needs purchasing.', 1;

            IF
            (
                SELECT COUNT(*) FROM dbo.SUPPLIER_QUOTATIONS
                WHERE PRID = @PRID
            ) NOT BETWEEN 1 AND 3
                THROW 50509, 'Record one to three quotations first.', 1;

            SELECT TOP (1)
                @WinnerID = q.QuotationID
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID AND s.IsActive = 1
            ORDER BY q.QuotedPrice, q.QuotationID;

            SELECT @RecommendedID = q.QuotationID
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID
              AND q.IsRecommended = 1
              AND s.IsActive = 1;

            IF @RecommendedID IS NULL OR @RecommendedID <> @WinnerID
                THROW 50511, 'Compare quotations again before creating the PO.', 1;

            -- Kani nga check kay ang gipili nga supplier dapat naay
            -- active quotation sa maong PR.
            SELECT
                @QuotationID = q.QuotationID,
                @Price = q.QuotedPrice
            FROM dbo.SUPPLIER_QUOTATIONS q
            INNER JOIN dbo.SUPPLIERS s ON s.SupplierID = q.SupplierID
            WHERE q.PRID = @PRID
              AND q.SupplierID = @SupplierID
              AND s.IsActive = 1;

            IF @QuotationID IS NULL
                THROW 50536, 'Select a supplier with an active quotation.', 1;

            IF CONVERT(DECIMAL(20,2), @Remaining) * @Price > 9999999999.99
                THROW 50512, 'The PO amount exceeds the supported amount.', 1;

            SET @Total = @Remaining * @Price;
            SET @Year = YEAR(SYSDATETIME());

            SELECT @Budget = BudgetAmount
            FROM dbo.PURCHASE_BUDGETS WITH (UPDLOCK, HOLDLOCK)
            WHERE BudgetYear = @Year AND IsActive = 1;

            SELECT @Committed = ISNULL(SUM(TotalAmount), 0)
            FROM dbo.PURCHASE_ORDERS WITH (UPDLOCK, HOLDLOCK)
            WHERE YEAR(DateIssued) = @Year
              AND Status IN
              (
                  'Approved', 'Sent to Supplier',
                  'Partially Delivered', 'Delivered'
              );

            IF @Budget IS NULL OR @Committed + @Total > @Budget
                THROW 50513, 'Configure a sufficient annual budget first.', 1;

            INSERT INTO dbo.PURCHASE_ORDERS
                (PRID, SupplierID, QuantityOrdered, UnitPrice, TotalAmount, Status)
            VALUES
                (@PRID, @SupplierID, @Remaining, @Price, @Total, 'Pending Approval');

            SET @POID = SCOPE_IDENTITY();
            SET @ResultID = @POID;

            INSERT INTO dbo.PO_PR_Mapping (POID, PRID)
            VALUES (@POID, @PRID);

            INSERT INTO dbo.PURCHASING_PO_TRACKING
                (POID, ExpectedDate, ReceivedBeforeOrder)
            VALUES
                (@POID, @ExpectedDate, @Received);

            UPDATE dbo.PURCHASE_REQUESTS
            SET Status = 'Pending Approval'
            WHERE PRID = @PRID;

            -- Kani nga notification kay para sa Manager/Admin nga
            -- mo-review sa bag-ong PO.
            INSERT INTO dbo.NOTIFICATIONS
                (RecipientUserID, NotificationType, Title, Message,
                 RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
            SELECT DISTINCT
                u.UserID, 'PO_PENDING_APPROVAL', 'Purchase order awaiting approval',
                CONCAT('PO #', @POID, ' for PR #', @PRID,
                       ' is awaiting your approval.'),
                'PURCHASE_ORDER', @POID, 0, SYSDATETIME()
            FROM dbo.USERS u
            INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID
            WHERE u.IsActive = 1
              AND r.IsActive = 1
              AND r.RoleName IN (N'Admin', N'Manager')
              AND u.UserID <> @ActorUserID;

            SET @Message = N'PO created for the remaining quantity and awaiting approval.';
        END
        ELSE IF @Action = 'RejectPO'
        BEGIN
            IF @Notes IS NULL
                THROW 50515, 'A rejection reason is required.', 1;

            SELECT @PRID = PRID
            FROM dbo.PURCHASE_ORDERS WITH (UPDLOCK, HOLDLOCK)
            WHERE POID = @POID AND Status = 'Pending Approval';

            IF @PRID IS NULL
                THROW 50516, 'Only a pending PO can be rejected.', 1;

            UPDATE dbo.PURCHASE_ORDERS
            SET Status = 'Rejected'
            WHERE POID = @POID AND Status = 'Pending Approval';

            IF NOT EXISTS
            (
                SELECT 1 FROM dbo.PURCHASING_PO_TRACKING WHERE POID = @POID
            )
                INSERT INTO dbo.PURCHASING_PO_TRACKING (POID)
                VALUES (@POID);

            UPDATE dbo.PURCHASING_PO_TRACKING
            SET DecisionReason = @Notes WHERE POID = @POID;

            UPDATE dbo.PURCHASE_REQUESTS
            SET Status = 'Rejected'
            WHERE PRID = @PRID
               OR PRID IN (SELECT PRID FROM dbo.PO_PR_Mapping WHERE POID = @POID);

            INSERT INTO dbo.NOTIFICATIONS
                (RecipientUserID, NotificationType, Title, Message,
                 RelatedEntityType, RelatedEntityID, IsRead, CreatedAt)
            SELECT DISTINCT
                pr.CreatedByUserID, 'PO_REJECTED',
                'Purchase order rejected', @Notes,
                'PURCHASE_ORDER', @POID, 0, SYSDATETIME()
            FROM dbo.PURCHASE_REQUESTS pr
            WHERE pr.PRID = @PRID
               OR pr.PRID IN (SELECT PRID FROM dbo.PO_PR_Mapping WHERE POID = @POID);

            UPDATE dbo.NOTIFICATIONS
            SET IsRead = 1, ReadAt = SYSDATETIME()
            WHERE NotificationType = 'PO_PENDING_APPROVAL'
              AND RelatedEntityType = 'PURCHASE_ORDER'
              AND RelatedEntityID = @POID
              AND IsRead = 0;

            SELECT TOP (1)
                @RequisitionID = rr.OriginRequisitionID
            FROM dbo.PURCHASE_REQUESTS pr
            INNER JOIN dbo.REPLENISHMENT_REQUESTS rr ON rr.RepFID = pr.RepFID
            WHERE pr.PRID = @PRID;

            -- Kani nga block kay mo-balik sa requisition ngadto sa
            -- Rejected aron makita ang Revise button sa Requisition
            -- History. Safe ra kung walay laing active PO, walay
            -- nadawat, ug walay fully allocated nga detail.
            IF @RequisitionID IS NOT NULL
               AND EXISTS
               (
                   SELECT 1 FROM dbo.REQUISITIONS
                   WHERE RequisitionID = @RequisitionID AND Status = 'Approved'
               )
               AND NOT EXISTS
               (
                   SELECT 1
                   FROM dbo.REPLENISHMENT_REQUESTS rr
                   INNER JOIN dbo.PURCHASE_REQUESTS pr ON pr.RepFID = rr.RepFID
                   INNER JOIN dbo.PURCHASE_ORDERS po ON po.PRID = pr.PRID
                   WHERE rr.OriginRequisitionID = @RequisitionID
                     AND po.POID <> @POID
                     AND po.Status IN ('Approved', 'Sent to Supplier', 'Partially Delivered', 'Delivered')
               )
               AND NOT EXISTS
               (
                   SELECT 1 FROM dbo.REPLENISHMENT_REQUESTS
                   WHERE OriginRequisitionID = @RequisitionID
                     AND QuantityReceived > 0
               )
               AND NOT EXISTS
               (
                   SELECT 1 FROM dbo.REQUISITION_DETAILS
                   WHERE RequisitionID = @RequisitionID
                     AND Status IN ('Approved', 'Fulfilled')
               )
               AND NOT EXISTS
               (
                   SELECT 1 FROM dbo.DELIVERIES
                   WHERE RequisitionID = @RequisitionID
               )
            BEGIN
                EXEC dbo.usp_Requisition_ReleaseForRevision
                    @RequisitionID = @RequisitionID,
                    @ActorUserID = @ActorUserID;

                UPDATE dbo.REQUISITIONS
                SET Status = 'Rejected',
                    RejectionReason = CONCAT('Purchase order rejected: ', COALESCE(@Notes, '')),
                    ArchivedAt = NULL
                WHERE RequisitionID = @RequisitionID
                  AND Status = 'Approved';

                UPDATE dbo.REQUISITION_DETAILS
                SET Status = 'Rejected'
                WHERE RequisitionID = @RequisitionID
                  AND Status IN ('Pending', 'Partially Fulfilled');

                SET @Message = N'PO rejected. The requisition was returned to the requestor for revision.';
            END
            ELSE
                SET @Message = N'PO rejected and Purchasing notified.';
        END
        ELSE IF @Action = 'RecordDR'
        BEGIN
            EXEC dbo.usp_PurchasingWorkspace_ActionWithDeliveryReference
                @ActorUserID = @ActorUserID,
                @Action = @Action,
                @Payload = @Payload,
                @SuppressResultSelect = 1,
                @OutID = @DRID OUTPUT,
                @OutMessage = @Message OUTPUT,
                @OutDeliveryReference = @DeliveryReference OUTPUT;

            IF @DRID IS NOT NULL
               AND EXISTS
               (
                   SELECT 1 FROM dbo.DELIVERY_RECEIPT_DETAILS
                   WHERE DRID = @DRID AND QuantityAccepted > 0
               )
            BEGIN
                -- Kani nga call kay dayon mo-update sa stock ug
                -- mo-allocate sa naghuwat nga requisitions.
                EXEC dbo.usp_Purchasing_ReceiveCheckedDR
                    @ActorUserID = @ActorUserID,
                    @DRID = @DRID;

                SET @Message = N'DR recorded and accepted items were added to stock.';
            END;

            COMMIT TRANSACTION;

            SELECT @DRID AS ID, @Message AS Message, @DeliveryReference AS DeliveryReference;
            RETURN;
        END
        ELSE
        BEGIN
            EXEC dbo.usp_PurchasingWorkspace_ActionWithDeliveryReference
                @ActorUserID = @ActorUserID,
                @Action = @Action,
                @Payload = @Payload;

            COMMIT TRANSACTION;
            RETURN;
        END;

        INSERT INTO dbo.USER_AUDIT_LOGS
            (ActorUserID, TargetUserID, ActionType, Description)
        VALUES
            (@ActorUserID, @ActorUserID, 'PURCHASING_ACTION',
             CONCAT(@Action, '; PR=', @PRID, '; PO=', @POID, '; ', @Message));

        COMMIT TRANSACTION;

        SELECT @ResultID AS ID, @Message AS Message;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ============================================================================
   6. REPORTS: Consistent RF-#### Formatting & Split Delivery Progress
   ============================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Report_Audit
    @ActorUserID INT,
    @ReportCode VARCHAR(60),
    @DateFrom DATE = NULL,
    @DateTo DATE = NULL,
    @Status VARCHAR(40) = NULL,
    @RequestorUserID INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS
    (
        SELECT 1 FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID
          AND u.IsActive = 1
          AND p.PermissionCode = 'reports.audit'
    )
        THROW 50808, 'You do not have permission to view audit and security reports.', 1;

    DECLARE @DateToEnd DATETIME2(0) =
        CASE WHEN @DateTo IS NOT NULL THEN DATEADD(SECOND, 86399, CAST(@DateTo AS DATETIME2(0))) ELSE NULL END;

    DECLARE @FilterDesc NVARCHAR(1000) = CONCAT(
        'DateFrom=', ISNULL(CONVERT(VARCHAR(10), @DateFrom, 23), 'All'),
        '; DateTo=', ISNULL(CONVERT(VARCHAR(10), @DateTo, 23), 'All'),
        '; Status=', ISNULL(@Status, 'All'),
        '; UserID=', ISNULL(CAST(@RequestorUserID AS VARCHAR(20)), 'All')
    );

    DECLARE @RowCount INT = 0;

    IF @ReportCode = 'AUD_PRINT_SIGNATURE'
    BEGIN
        DECLARE @SigAudit TABLE
        (
            EventDate DATETIME2(0),
            Category VARCHAR(30),
            DocumentType NVARCHAR(80),
            DocumentRef VARCHAR(40),
            StageOrAction VARCHAR(40),
            ActorName NVARCHAR(200),
            ActorRole NVARCHAR(100),
            HashPrefix VARCHAR(20),
            IntegrityStatus VARCHAR(30),
            Details NVARCHAR(500)
        );

        INSERT INTO @SigAudit
        SELECT
            ds.SignedAt,
            'Digital Signature',
            CASE ds.DocumentType
                WHEN 'PURCHASE_ORDER' THEN N'Purchase Order'
                WHEN 'RECEIVING_REPORT' THEN N'Receiving Report'
                WHEN 'STOCK_CARD' THEN N'Stock Card'
                WHEN 'CORRECTION_REPORT' THEN N'Correction Report'
                WHEN 'REQUISITION' THEN N'Requisition Form'
                WHEN 'REPLENISHMENT_REQUEST' THEN N'Replenishment Request'
                WHEN 'ACKNOWLEDGEMENT_RECEIPT' THEN N'Acknowledgement Receipt'
                WHEN 'DELIVERY_CHECK' THEN N'Delivery Check'
                WHEN 'RETURN_SLIP' THEN N'Return Slip'
                ELSE ds.DocumentType
            END,
            CASE WHEN ds.DocumentType = N'REQUISITION' THEN dbo.fn_FormatRequisitionCode(ds.DocumentID) ELSE CONCAT('#', ds.DocumentID) END,
            ds.Stage,
            ds.SignerName,
            ds.SignerRole,
            LEFT(ds.DocumentHash, 12),
            CASE
                WHEN ds.IsActive = 0 THEN 'Revoked'
                WHEN ds.DocumentHash = dbo.fn_DocumentSignatureHash(ds.DocumentType, ds.DocumentID) THEN 'Verified'
                ELSE 'Snapshot Changed'
            END,
            CASE
                WHEN ds.IsActive = 0 THEN ISNULL(ds.RevokeReason, N'Revoked')
                ELSE N'Confirmed digital signature'
            END
        FROM dbo.DOCUMENT_SIGNATURES ds
        WHERE (@DateFrom IS NULL OR ds.SignedAt >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR ds.SignedAt <= @DateToEnd)
          AND (@RequestorUserID IS NULL OR ds.SignerUserID = @RequestorUserID)
          AND (NULLIF(@Status, '') IS NULL OR ds.DocumentType = @Status)
        UNION ALL
        SELECT
            ral.CreatedAt,
            'Report / Print',
            ral.ReportCode,
            CONCAT('LOG-', ral.ReportAuditID),
            CASE ral.ActionType
                WHEN 'GENERATE' THEN 'Viewed'
                WHEN 'PRINT' THEN 'Printed'
                WHEN 'DOC_PRINT' THEN 'Printed Document'
                WHEN 'EXPORT_CSV' THEN 'Exported (CSV)'
                WHEN 'EXPORT_EXCEL' THEN 'Exported (Excel)'
                ELSE ral.ActionType
            END,
            LTRIM(RTRIM(CONCAT(u.FirstName, ' ', u.LastName))),
            ral.ActorRole,
            N'—',
            'Logged',
            ISNULL(ral.FilterSummary, N'')
        FROM dbo.REPORT_AUDIT_LOGS ral
        INNER JOIN dbo.USERS u ON u.UserID = ral.ActorUserID
        WHERE (@DateFrom IS NULL OR ral.CreatedAt >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR ral.CreatedAt <= @DateToEnd)
          AND (@RequestorUserID IS NULL OR ral.ActorUserID = @RequestorUserID)
          AND (NULLIF(@Status, '') IS NULL OR ral.ActionType = @Status);

        SELECT @RowCount = COUNT(*) FROM @SigAudit;

        SELECT
            @RowCount AS TotalEvents,
            ISNULL(SUM(CASE WHEN Category = 'Digital Signature' THEN 1 ELSE 0 END), 0) AS SignatureEvents,
            ISNULL(SUM(CASE WHEN IntegrityStatus = 'Verified' THEN 1 ELSE 0 END), 0) AS VerifiedSignatures,
            ISNULL(SUM(CASE WHEN IntegrityStatus = 'Revoked' THEN 1 ELSE 0 END), 0) AS RevokedSignatures,
            ISNULL(SUM(CASE WHEN Category = 'Report / Print' THEN 1 ELSE 0 END), 0) AS ReportPrintEvents
        FROM @SigAudit;

        SELECT * FROM @SigAudit ORDER BY EventDate DESC;
    END
    ELSE IF @ReportCode = 'AUD_CORRECTION_HISTORY'
    BEGIN
        DECLARE @CorHist TABLE
        (
            EventDate DATETIME2(0),
            RecordType VARCHAR(40),
            DocumentRef NVARCHAR(120),
            ActorName NVARCHAR(200),
            Summary NVARCHAR(1000),
            Status VARCHAR(30)
        );

        INSERT INTO @CorHist
        SELECT
            ISNULL(d.CorrectedAt, d.GeneratedDate),
            'AR Discrepancy / Correction',
            d.ARCode,
            CASE WHEN cor.UserID IS NOT NULL THEN LTRIM(RTRIM(CONCAT(cor.FirstName, ' ', cor.LastName)))
                 ELSE LTRIM(RTRIM(CONCAT(req.FirstName, ' ', req.LastName))) END,
            CONCAT(
                'Discrepancy: ', ISNULL(d.DiscrepancyNotes, N'—'),
                CASE WHEN d.CorrectionNotes IS NOT NULL THEN CONCAT(' | Correction: ', d.CorrectionNotes) ELSE '' END
            ),
            CASE WHEN d.DiscrepancyResolvedAt IS NOT NULL THEN 'Resolved' WHEN d.CorrectedAt IS NOT NULL THEN 'Corrected' ELSE 'Open' END
        FROM dbo.DELIVERIES d
        INNER JOIN dbo.USERS req ON req.UserID = d.RequestorUserID
        LEFT JOIN dbo.USERS cor ON cor.UserID = d.CorrectedByUserID
        WHERE (NULLIF(LTRIM(RTRIM(d.DiscrepancyNotes)), N'') IS NOT NULL OR d.CorrectedAt IS NOT NULL)
          AND (@DateFrom IS NULL OR ISNULL(d.CorrectedAt, d.GeneratedDate) >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR ISNULL(d.CorrectedAt, d.GeneratedDate) <= @DateToEnd)
          AND (@RequestorUserID IS NULL OR d.CorrectedByUserID = @RequestorUserID OR d.RequestorUserID = @RequestorUserID)
        UNION ALL
        SELECT
            ISNULL(ds.RevokedAt, ds.SignedAt),
            'Signature Revoked / Superseded',
            CONCAT(
                CASE ds.DocumentType
                    WHEN 'PURCHASE_ORDER' THEN N'Purchase Order'
                    WHEN 'RECEIVING_REPORT' THEN N'Receiving Report'
                    WHEN 'STOCK_CARD' THEN N'Stock Card'
                    WHEN 'CORRECTION_REPORT' THEN N'Correction Report'
                    WHEN 'REQUISITION' THEN N'Requisition Form'
                    WHEN 'REPLENISHMENT_REQUEST' THEN N'Replenishment Request'
                    WHEN 'ACKNOWLEDGEMENT_RECEIPT' THEN N'Acknowledgement Receipt'
                    WHEN 'DELIVERY_CHECK' THEN N'Delivery Check'
                    WHEN 'RETURN_SLIP' THEN N'Return Slip'
                    ELSE ds.DocumentType
                END,
                N' #', ds.DocumentID, N' (', ds.Stage, N')'
            ),
            LTRIM(RTRIM(CONCAT(rv.FirstName, ' ', rv.LastName))),
            ISNULL(ds.RevokeReason, N'Revoked'),
            'Revoked'
        FROM dbo.DOCUMENT_SIGNATURES ds
        LEFT JOIN dbo.USERS rv ON rv.UserID = ds.RevokedByUserID
        WHERE ds.IsActive = 0
          AND (@DateFrom IS NULL OR ISNULL(ds.RevokedAt, ds.SignedAt) >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR ISNULL(ds.RevokedAt, ds.SignedAt) <= @DateToEnd)
          AND (@RequestorUserID IS NULL OR ds.RevokedByUserID = @RequestorUserID);

        SELECT @RowCount = COUNT(*) FROM @CorHist;

        SELECT
            @RowCount AS TotalCorrections,
            ISNULL(SUM(CASE WHEN RecordType = 'AR Discrepancy / Correction' THEN 1 ELSE 0 END), 0) AS DeliveryCorrections,
            ISNULL(SUM(CASE WHEN RecordType = 'Signature Revoked / Superseded' THEN 1 ELSE 0 END), 0) AS SignatureRevocations
        FROM @CorHist;

        SELECT * FROM @CorHist ORDER BY EventDate DESC;
    END
    ELSE IF @ReportCode = 'AUD_USER_ACTIVITY'
    BEGIN
        DECLARE @Activity TABLE
        (
            AuditID BIGINT,
            ActionDate DATETIME2(0),
            ActorName NVARCHAR(200),
            ActorRole NVARCHAR(100),
            ActionType VARCHAR(60),
            TargetUser NVARCHAR(200),
            Description NVARCHAR(1000)
        );

        INSERT INTO @Activity
        SELECT TOP (1000)
            a.AuditID,
            a.ActionDate,
            LTRIM(RTRIM(CONCAT(actor.FirstName, ' ', actor.LastName))),
            r.RoleName,
            a.ActionType,
            CASE WHEN target.UserID IS NOT NULL
                 THEN LTRIM(RTRIM(CONCAT(target.FirstName, ' ', target.LastName)))
                 ELSE N'—' END,
            a.Description
        FROM dbo.USER_AUDIT_LOGS a
        INNER JOIN dbo.USERS actor ON actor.UserID = a.ActorUserID
        INNER JOIN dbo.ROLES r ON r.RoleID = actor.RoleID
        LEFT JOIN dbo.USERS target ON target.UserID = a.TargetUserID
        WHERE (@DateFrom IS NULL OR a.ActionDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR a.ActionDate <= @DateToEnd)
          AND (@RequestorUserID IS NULL OR a.ActorUserID = @RequestorUserID)
          AND (NULLIF(@Status, '') IS NULL OR a.ActionType = @Status)
        ORDER BY a.ActionDate DESC, a.AuditID DESC;

        SELECT @RowCount = COUNT(*) FROM @Activity;

        SELECT
            @RowCount AS TotalActivities,
            COUNT(DISTINCT ActorName) AS DistinctActors,
            COUNT(DISTINCT ActionType) AS DistinctActionTypes
        FROM @Activity;

        SELECT * FROM @Activity ORDER BY ActionDate DESC, AuditID DESC;
    END
    ELSE
        THROW 50809, 'Unknown audit report code.', 1;

    EXEC dbo.usp_Report_LogAction
        @ActorUserID = @ActorUserID,
        @ReportCode = @ReportCode,
        @ActionType = 'GENERATE',
        @FilterSummary = @FilterDesc,
        @RowCount = @RowCount;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Report_Requisition
    @ActorUserID INT,
    @ReportCode VARCHAR(60),
    @DateFrom DATE = NULL,
    @DateTo DATE = NULL,
    @ItemID INT = NULL,
    @CategoryID INT = NULL,
    @Status VARCHAR(40) = NULL,
    @RequestorUserID INT = NULL,
    @DepartmentRole NVARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @RoleName NVARCHAR(100);
    SELECT @RoleName = r.RoleName
    FROM dbo.USERS u INNER JOIN dbo.ROLES r ON r.RoleID = u.RoleID
    WHERE u.UserID = @ActorUserID AND u.IsActive = 1;

    IF NOT EXISTS
    (
        SELECT 1 FROM dbo.USERS u
        INNER JOIN dbo.ROLE_PERMISSIONS rp ON rp.RoleID = u.RoleID
        INNER JOIN dbo.PERMISSIONS p ON p.PermissionID = rp.PermissionID
        WHERE u.UserID = @ActorUserID AND p.PermissionCode = 'reports.view'
    )
        THROW 50805, 'You do not have permission to view requisition reports.', 1;

    /* Row-level scoping: Staff sees only their own requisitions. */
    DECLARE @ScopedRequestorID INT =
        CASE WHEN @RoleName = N'Staff' THEN @ActorUserID ELSE @RequestorUserID END;

    DECLARE @DateToEnd DATETIME2(0) =
        CASE WHEN @DateTo IS NOT NULL THEN DATEADD(SECOND, 86399, CAST(@DateTo AS DATETIME2(0))) ELSE NULL END;

    DECLARE @FilterDesc NVARCHAR(1000) = CONCAT(
        'DateFrom=', ISNULL(CONVERT(VARCHAR(10), @DateFrom, 23), 'All'),
        '; DateTo=', ISNULL(CONVERT(VARCHAR(10), @DateTo, 23), 'All'),
        '; Status=', ISNULL(@Status, 'All'),
        '; Requestor=', ISNULL(CAST(@ScopedRequestorID AS VARCHAR(20)), 'All'),
        '; Role=', ISNULL(@DepartmentRole, 'All')
    );

    DECLARE @RowCount INT = 0;

    IF @ReportCode IN ('REQ_REGISTER', 'REQ_FULFILLMENT_RATE')
    BEGIN
        DECLARE @Reqs TABLE
        (
            RequisitionID INT,
            RFCode VARCHAR(20),
            RequestDate DATETIME2(0),
            RequiredDate DATE,
            RequestorName NVARCHAR(200),
            RequestorRole NVARCHAR(100),
            ApproverName NVARCHAR(200),
            Status VARCHAR(30),
            LineCount INT,
            TotalRequested INT,
            TotalApproved INT,
            TotalFulfilled INT,
            FulfillmentRatePct DECIMAL(6,2),
            ApprovedDate DATETIME2(0),
            Justification NVARCHAR(500)
        );

        INSERT INTO @Reqs
        SELECT
            r.RequisitionID,
            dbo.fn_FormatRequisitionCode(r.RequisitionID),
            r.RequestDate,
            r.RequiredDate,
            LTRIM(RTRIM(CONCAT(req.FirstName, ' ', req.LastName))),
            reqRole.RoleName,
            CASE WHEN ap.UserID IS NOT NULL THEN LTRIM(RTRIM(CONCAT(ap.FirstName, ' ', ap.LastName))) ELSE N'—' END,
            r.Status,
            COUNT(rd.RequisitionDetailID),
            ISNULL(SUM(rd.QuantityRequested), 0),
            ISNULL(SUM(ISNULL(rd.QuantityApproved, 0)), 0),
            ISNULL(SUM(ISNULL(doneAr.DoneQty, 0)), 0),
            CASE
                WHEN ISNULL(SUM(rd.QuantityRequested), 0) > 0
                    THEN CAST(ISNULL(SUM(ISNULL(doneAr.DoneQty, 0)), 0) * 100.0
                        / SUM(rd.QuantityRequested) AS DECIMAL(6,2))
                ELSE 0
            END,
            r.ApprovedDate,
            r.Justification
        FROM dbo.REQUISITIONS r
        INNER JOIN dbo.USERS req ON req.UserID = r.RequestorUserID
        INNER JOIN dbo.ROLES reqRole ON reqRole.RoleID = req.RoleID
        LEFT JOIN dbo.USERS ap ON ap.UserID = r.DepartmentHeadUserID
        LEFT JOIN dbo.REQUISITION_DETAILS rd ON rd.RequisitionID = r.RequisitionID
        LEFT JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
        OUTER APPLY
        (
            SELECT SUM(di2.Quantity) AS DoneQty
            FROM dbo.DELIVERY_ITEMS di2
            INNER JOIN dbo.DELIVERIES d2 ON d2.DeliveryID = di2.DeliveryID
            WHERE d2.RequisitionID = rd.RequisitionID
              AND d2.Status = N'Completed'
              AND di2.ItemID = rd.ItemID
        ) doneAr
        WHERE (@ScopedRequestorID IS NULL OR r.RequestorUserID = @ScopedRequestorID)
          AND (NULLIF(@DepartmentRole, N'') IS NULL OR reqRole.RoleName = @DepartmentRole)
          AND (@DateFrom IS NULL OR r.RequestDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR r.RequestDate <= @DateToEnd)
          AND (NULLIF(@Status, '') IS NULL OR r.Status = @Status)
          AND (@ItemID IS NULL OR rd.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID)
        GROUP BY
            r.RequisitionID, r.RequestDate, r.RequiredDate,
            req.FirstName, req.LastName, reqRole.RoleName,
            ap.UserID, ap.FirstName, ap.LastName,
            r.Status, r.ApprovedDate, r.Justification;

        SELECT @RowCount = COUNT(*) FROM @Reqs;

        SELECT
            @RowCount AS TotalRequisitions,
            ISNULL(SUM(TotalRequested), 0) AS TotalRequestedUnits,
            ISNULL(SUM(TotalApproved), 0) AS TotalApprovedUnits,
            ISNULL(SUM(TotalFulfilled), 0) AS TotalFulfilledUnits,
            CASE
                WHEN ISNULL(SUM(TotalRequested), 0) > 0
                    THEN CAST(ISNULL(SUM(TotalFulfilled), 0) * 100.0 / SUM(TotalRequested) AS DECIMAL(6,2))
                ELSE 0
            END AS OverallFulfillmentPct
        FROM @Reqs;

        SELECT * FROM @Reqs ORDER BY RequestDate DESC, RequisitionID DESC;
    END
    ELSE IF @ReportCode = 'REQ_STATUS_SUMMARY'
    BEGIN
        DECLARE @Summary TABLE
        (
            Status VARCHAR(30),
            RequisitionCount INT,
            TotalRequested INT,
            TotalApproved INT,
            SharePct DECIMAL(6,2)
        );

        DECLARE @TotalReqCount INT;
        SELECT @TotalReqCount = COUNT(DISTINCT r.RequisitionID)
        FROM dbo.REQUISITIONS r
        INNER JOIN dbo.USERS req ON req.UserID = r.RequestorUserID
        INNER JOIN dbo.ROLES reqRole ON reqRole.RoleID = req.RoleID
        LEFT JOIN dbo.REQUISITION_DETAILS rd ON rd.RequisitionID = r.RequisitionID
        LEFT JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
        WHERE (@ScopedRequestorID IS NULL OR r.RequestorUserID = @ScopedRequestorID)
          AND (NULLIF(@DepartmentRole, N'') IS NULL OR reqRole.RoleName = @DepartmentRole)
          AND (@DateFrom IS NULL OR r.RequestDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR r.RequestDate <= @DateToEnd)
          AND (@ItemID IS NULL OR rd.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID);

        INSERT INTO @Summary
        SELECT
            r.Status,
            COUNT(DISTINCT r.RequisitionID),
            ISNULL(SUM(rd.QuantityRequested), 0),
            ISNULL(SUM(ISNULL(rd.QuantityApproved, 0)), 0),
            CASE
                WHEN @TotalReqCount > 0
                    THEN CAST(COUNT(DISTINCT r.RequisitionID) * 100.0 / @TotalReqCount AS DECIMAL(6,2))
                ELSE 0
            END
        FROM dbo.REQUISITIONS r
        INNER JOIN dbo.USERS req ON req.UserID = r.RequestorUserID
        INNER JOIN dbo.ROLES reqRole ON reqRole.RoleID = req.RoleID
        LEFT JOIN dbo.REQUISITION_DETAILS rd ON rd.RequisitionID = r.RequisitionID
        LEFT JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
        WHERE (@ScopedRequestorID IS NULL OR r.RequestorUserID = @ScopedRequestorID)
          AND (NULLIF(@DepartmentRole, N'') IS NULL OR reqRole.RoleName = @DepartmentRole)
          AND (@DateFrom IS NULL OR r.RequestDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR r.RequestDate <= @DateToEnd)
          AND (@ItemID IS NULL OR rd.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID)
        GROUP BY r.Status;

        SELECT @RowCount = COUNT(*) FROM @Summary;

        SELECT
            ISNULL(@TotalReqCount, 0) AS TotalRequisitions,
            ISNULL(SUM(TotalRequested), 0) AS TotalRequested,
            ISNULL(SUM(TotalApproved), 0) AS TotalApproved
        FROM @Summary;

        SELECT * FROM @Summary ORDER BY RequisitionCount DESC, Status ASC;
    END
    ELSE IF @ReportCode = 'REQ_REQUESTOR_USAGE'
    BEGIN
        DECLARE @Usage TABLE
        (
            RequestorName NVARCHAR(200),
            DepartmentRole NVARCHAR(100),
            CategoryName NVARCHAR(100),
            ItemCode VARCHAR(30),
            ItemName NVARCHAR(200),
            RequisitionCount INT,
            QuantityRequested INT,
            QuantityApproved INT,
            EstimatedCost DECIMAL(18,2)
        );

        INSERT INTO @Usage
        SELECT
            LTRIM(RTRIM(CONCAT(req.FirstName, ' ', req.LastName))),
            reqRole.RoleName,
            ISNULL(c.CategoryName, N'Uncategorized'),
            i.ItemCode,
            i.ItemName,
            COUNT(DISTINCT r.RequisitionID),
            SUM(rd.QuantityRequested),
            SUM(ISNULL(rd.QuantityApproved, 0)),
            SUM(CAST(ISNULL(rd.QuantityApproved, rd.QuantityRequested) AS DECIMAL(18,2)) * i.UnitPrice)
        FROM dbo.REQUISITIONS r
        INNER JOIN dbo.REQUISITION_DETAILS rd ON rd.RequisitionID = r.RequisitionID
        INNER JOIN dbo.ITEMS i ON i.ItemID = rd.ItemID
        LEFT JOIN dbo.CATEGORIES c ON c.CategoryID = i.CategoryID
        INNER JOIN dbo.USERS req ON req.UserID = r.RequestorUserID
        INNER JOIN dbo.ROLES reqRole ON reqRole.RoleID = req.RoleID
        WHERE r.Status IN ('Approved', 'Fulfilled')
          AND (@ScopedRequestorID IS NULL OR r.RequestorUserID = @ScopedRequestorID)
          AND (NULLIF(@DepartmentRole, N'') IS NULL OR reqRole.RoleName = @DepartmentRole)
          AND (@DateFrom IS NULL OR r.RequestDate >= CAST(@DateFrom AS DATETIME2(0)))
          AND (@DateToEnd IS NULL OR r.RequestDate <= @DateToEnd)
          AND (@ItemID IS NULL OR rd.ItemID = @ItemID)
          AND (@CategoryID IS NULL OR i.CategoryID = @CategoryID)
        GROUP BY
            req.FirstName, req.LastName, reqRole.RoleName,
            c.CategoryName, i.ItemCode, i.ItemName;

        SELECT @RowCount = COUNT(*) FROM @Usage;

        SELECT
            @RowCount AS UsageLines,
            ISNULL(SUM(QuantityRequested), 0) AS TotalRequested,
            ISNULL(SUM(QuantityApproved), 0) AS TotalApproved,
            ISNULL(SUM(EstimatedCost), 0) AS TotalEstimatedCost
        FROM @Usage;

        SELECT * FROM @Usage ORDER BY EstimatedCost DESC, RequestorName ASC;
    END
    ELSE
        THROW 50809, 'Unknown requisition report code.', 1;

    EXEC dbo.usp_Report_LogAction
        @ActorUserID = @ActorUserID,
        @ReportCode = @ReportCode,
        @ActionType = 'GENERATE',
        @FilterSummary = @FilterDesc,
        @RowCount = @RowCount;
END;
GO
