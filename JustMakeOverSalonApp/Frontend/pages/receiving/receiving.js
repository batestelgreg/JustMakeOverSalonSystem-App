/**
 * Kani nga receiving page module kay para sa checked supplier deliveries
 * (gikan sa Purchasing), receiving history ug manual receipts (flowchart
 * Figure 8.B). Ang RepF dili na direkta i-receive dinhi: ang stock gikan
 * sa supplier moagi sa PO -> Delivery Check -> Checked Supplier Deliveries.
 * ANG SUBMIT KAY MO-GAMIT SA usa ra nga engine (usp_Inventory_ReceiveStock
 * pinaagi sa ReceivingSubmit) mao nga walay duplication sa receiving flow.
 */
import { invoke } from '../../assets/js/core/bridge.js';
import { hasPermission } from '../../assets/js/core/state.js';
import { showToast } from '../../assets/js/components/toast.js';
import { highlightTargetRow } from '../../assets/js/core/notification-nav.js';
import { paginateTable } from '../../assets/js/components/data-table.js';
import { createSignaturePad } from '../../assets/js/components/signature-pad.js';
import {
    openSignatureDialog,
    findStageSignature,
    toPrintSignatureBlock
} from '../../assets/js/components/signature-modal.js';
import {
    printDocument,
    formatPrintDate
} from '../../assets/js/components/print-document.js';
import {
    formatRF,
    formatPO,
    formatDR,
    formatRepF,
    formatUnit,
    getExpiryInfo,
    padDocNumber
} from '../../assets/js/components/formatters.js';

// Kani nga helper kay para sa document numbers (RR-0001, etc.).
const pad = (value) => padDocNumber(value, 4) || '0000';

let historyData = [];
let itemsData = [];
let checkedDRsData = [];
let dispatchedPOsData = [];
let deliveryChecksData = [];
let refreshHandler = null;
let drBusy = false;
let modalRepF = null;
let selectedDRID = null;
let receiveSignaturePad = null;
let checkedDRSignaturePad = null;

/**
 * Kani nga init kay nag-wire sa mga buttons ug nag-load sa page data.
 * Ang params kay pwede magdala ug itemID gikan sa Inventory Receive button
 * aron direkta nga ma-open ang matching nga receipt form.
 */
export async function init(root, params = {}) {
    // Kani nga permission gating kay para makita ra ang mga actions
    // nga allowed sa user (receiving.manage = record receipt).
    applyPermissionGating(root);

    refreshHandler = () => reloadAll(root);
    root.querySelector('#btnRefreshReceiving')?.addEventListener('click', refreshHandler);

    root.querySelector('#btnReceiveWithoutReference')?.addEventListener('click', () => {
        openReceiveModal(root, null);
    });

    wireDeliveryCheckForm(root);
    wireModalClosers(root);
    wireReceiveForm(root);
    wireCheckedDRForm(root);

    await reloadAll(root);

    // Kani nga params handling kay para sa dalan gikan sa Inventory item
    // Receive button: kung naay checked DR para sa item, i-highlight kini;
    // kung wala, i-open ang manual receive nga naka-preselect ang item.
    const itemID = Number(params?.itemID);
    if (itemID > 0 && hasPermission('receiving.manage')) {
        const checkedDR = checkedDRsData.find((record) => record.ItemID === itemID);
        if (checkedDR) {
            highlightTargetRow(root, '#checkedDRTableBody [data-drid="' + checkedDR.DRID + '"]');
        } else if (itemsData.some((item) => item.ItemID === itemID)) {
            openReceiveModal(root, null, itemID);
        }
    }

    const highlightID = Number(params?.highlight?.id);

    // Kani nga highlight kay para sa PURCHASE_DELIVERY notification:
    // checked DR row una, unya history fallback kung na-receive na.
    if (params?.highlight?.type === 'checkeddr' && highlightID > 0) {
        highlightTargetRow(
            root,
            [
                '#checkedDRTableBody [data-drid="' + highlightID + '"]',
                '#drHistoryTableBody [data-drid="' + highlightID + '"]',
                '#historyTableBody [data-reference="DR-' + pad(highlightID) + '"]'
            ],
            params?.notification
        );
    }
}

/**
 * Kani nga reload kay nagkuha sa TANANG page data sa usa ra ka bridge call
 * (checked DRs + supplier delivery checks + history + items).
 */
async function reloadAll(root) {
    try {
        const overview = await invoke('ReceivingOverview');

        historyData = overview.history || [];
        itemsData = overview.items || [];
        checkedDRsData = overview.checkedDRs || [];
        dispatchedPOsData = overview.dispatchedPOs || [];
        deliveryChecksData = overview.deliveryChecks || [];

        renderDispatchedPOOptions(root);
        renderDeliveryChecksTable(root);
        renderCheckedDRTable(root);
        renderHistoryTable(root);
    } catch (error) {
        showToast('error', error.message);
        const checkedBody = root.querySelector('#checkedDRTableBody');
        if (checkedBody) {
            checkedBody.innerHTML = '<tr><td colspan="7" class="data-table__empty">' +
                'Checked deliveries could not be loaded.</td></tr>';
        }
    }
}

/**
 * Kani nga gating kay para sa buttons nga may data-requires attribute.
 */
function applyPermissionGating(root) {
    root.querySelectorAll('[data-requires]').forEach((control) => {
        if (!hasPermission(control.dataset.requires)) {
            control.disabled = true;
            control.title = 'You do not have permission for this action.';
        }
    });

    const drForm = root.querySelector('#drCheckForm');
    if (drForm && !hasPermission('receiving.manage')) {
        drForm.querySelectorAll('input, select, textarea, button').forEach((el) => {
            el.disabled = true;
        });
    }
}

function setDrStatusMessage(root, text) {
    const banner = root.querySelector('#receivingDrMessage');
    if (banner) {
        banner.textContent = text || '';
    }
}

function renderDispatchedPOOptions(root) {
    const select = root.querySelector('#drCheckPO');
    if (!select) {
        return;
    }

    const previous = select.value;
    select.innerHTML = '';

    const placeholder = document.createElement('option');
    placeholder.value = '';
    placeholder.textContent = dispatchedPOsData.length
        ? 'Select dispatched PO'
        : 'No dispatched POs awaiting supplier delivery';
    select.appendChild(placeholder);

    dispatchedPOsData.forEach((po) => {
        const option = document.createElement('option');
        option.value = String(po.POID);
        option.textContent =
            `${formatPO(po.POID)} \u2014 ${po.ItemName} (${po.SupplierName}) \u00b7 Outstanding: ${po.OutstandingQuantity}`;
        select.appendChild(option);
    });

    if (previous && dispatchedPOsData.some((p) => String(p.POID) === previous)) {
        select.value = previous;
    }

    updateDeliveryCheckHint(root);
}

function updateDeliveryCheckHint(root) {
    const hint = root.querySelector('#drCheckOutstanding');
    const select = root.querySelector('#drCheckPO');
    if (!hint || !select) {
        return;
    }

    const poID = Number(select.value);
    const po = dispatchedPOsData.find((p) => p.POID === poID);

    hint.textContent = po
        ? `${formatPO(po.POID)} (${po.SupplierName}): ordered ${po.QuantityOrdered}; accepted ${po.AcceptedQuantity}; stocked ${po.StockedQuantity}; outstanding ${po.OutstandingQuantity}${po.ExpectedDate ? '; expected ' + formatDate(po.ExpectedDate) : ''}${po.OriginRequisitionID ? ' \u00b7 ' + (po.OriginRFCode || formatRF(po.OriginRequisitionID)) : ''}. Accepted items are added to inventory immediately.`
        : 'Select a dispatched Purchase Order to see its outstanding balance and expected delivery date. Replacements use the same PO.';
}

function renderDeliveryChecksTable(root) {
    const body = root.querySelector('#drHistoryTableBody');
    if (!body) {
        return;
    }

    if (deliveryChecksData.length === 0) {
        body.innerHTML = '<tr><td colspan="11" class="data-table__empty">No supplier delivery checks recorded yet.</td></tr>';
        paginateTable(root.querySelector('#drHistoryTable'), { pageSize: 10, resetPage: true });
        return;
    }

    const canManage = hasPermission('receiving.manage');
    body.innerHTML = '';

    deliveryChecksData.forEach((record) => {
        const row = document.createElement('tr');
        row.dataset.drid = String(record.DRID);

        const openPO = dispatchedPOsData.find((p) => p.POID === record.POID);
        const handoffText = record.InventoryUpdated
            ? 'Stock updated'
            : record.RMID
                ? 'RM #' + record.RMID + ' pending'
                : Number(record.QuantityAccepted || 0) > 0
                    ? 'Pending stock entry'
                    : 'No accepted stock';

        const balanceText = Number(record.QuantityRejected || 0) > 0
            ? (openPO
                ? `Awaiting ${openPO.OutstandingQuantity} unit(s) on ${formatPO(record.POID)}`
                : 'No further supplier balance outstanding')
            : '\u2014';

        const cells = [
            formatDR(record.DRID),
            record.SupplierDRNumber || '\u2014',
            formatPO(record.POID),
            record.ItemName
                ? `${record.ItemName}${record.ItemCode ? ' (' + record.ItemCode + ')' : ''}${record.UnitOfMeasure ? ' \u00b7 ' + formatUnit(record.UnitOfMeasure, record.ContentSize) : ''}`
                : '\u2014',
            String(record.QuantityDelivered ?? 0),
            String(record.QuantityAccepted ?? 0),
            String(record.QuantityRejected ?? 0),
            (record.Status || '') + (record.Notes ? ': ' + record.Notes : ''),
            handoffText,
            balanceText
        ];

        cells.forEach((value) => {
            const cell = document.createElement('td');
            cell.textContent = value;
            row.appendChild(cell);
        });

        const actionsCell = document.createElement('td');
        const actionsWrap = document.createElement('div');
        actionsWrap.className = 'receiving-dr-actions';

        if (Number(record.QuantityRejected || 0) > 0) {
            const printBtn = document.createElement('button');
            printBtn.type = 'button';
            printBtn.className = 'btn btn--secondary btn--sm';
            printBtn.textContent = 'Print return slip';
            printBtn.addEventListener('click', () => printReturnSlip(root, record.DRID));
            actionsWrap.appendChild(printBtn);

            if (canManage && openPO) {
                const emailBtn = document.createElement('button');
                emailBtn.type = 'button';
                emailBtn.className = 'btn btn--ghost btn--sm';
                emailBtn.textContent = 'Replacement email';
                emailBtn.addEventListener('click', () => promptAndSendReplacementEmail(root, record, openPO));
                actionsWrap.appendChild(emailBtn);

                if (record.SupplierDRNumber && !record.ReplacementRequestedAt) {
                    const reqBtn = document.createElement('button');
                    reqBtn.type = 'button';
                    reqBtn.className = 'btn btn--ghost btn--sm';
                    reqBtn.textContent = 'Mark replacement requested';
                    reqBtn.addEventListener('click', () => markReplacementSent(root, record.DRID));
                    actionsWrap.appendChild(reqBtn);
                }

                const prepBtn = document.createElement('button');
                prepBtn.type = 'button';
                prepBtn.className = 'btn btn--primary btn--sm';
                prepBtn.textContent = 'Record replacement';
                prepBtn.addEventListener('click', () => prepareReplacementForm(root, record, openPO));
                actionsWrap.appendChild(prepBtn);
            }
        }

        if (actionsWrap.children.length === 0) {
            actionsCell.textContent = '\u2014';
        } else {
            actionsCell.appendChild(actionsWrap);
        }

        row.appendChild(actionsCell);
        body.appendChild(row);
    });

    paginateTable(root.querySelector('#drHistoryTable'), { pageSize: 10 });
}

function wireDeliveryCheckForm(root) {
    const form = root.querySelector('#drCheckForm');
    const select = root.querySelector('#drCheckPO');
    if (!form || !select) {
        return;
    }

    select.addEventListener('change', () => updateDeliveryCheckHint(root));

    form.addEventListener('submit', async (event) => {
        event.preventDefault();
        if (drBusy || !hasPermission('receiving.manage')) {
            return;
        }

        const poID = Number(select.value);
        const delivered = Number(form.elements.delivered.value);
        const accepted = Number(form.elements.accepted.value);
        const rejected = Number(form.elements.rejected.value);
        const notes = String(form.elements.notes.value || '').trim();

        const po = dispatchedPOsData.find((p) => p.POID === poID);
        if (!po) {
            showToast('error', 'Select a dispatched Purchase Order first.');
            return;
        }

        if (![delivered, accepted, rejected].every(Number.isInteger)
            || delivered <= 0
            || accepted < 0
            || rejected < 0
            || delivered !== accepted + rejected) {
            showToast('error', 'Delivered quantity must be positive and equal accepted plus rejected.');
            return;
        }

        if (accepted > po.OutstandingQuantity) {
            showToast('error', 'Accepted quantity cannot exceed the PO outstanding quantity.');
            return;
        }

        if (rejected > 0 && !notes) {
            showToast('error', 'Describe the rejected items before recording the delivery.');
            form.elements.notes.focus();
            return;
        }

        const sig = await openSignatureDialog({
            title: 'Sign Supplier Delivery Check',
            message: `Sign as checker to record supplier delivery for ${formatPO(po.POID)} (${po.ItemName}: ${delivered} delivered, ${accepted} accepted, ${rejected} rejected).`,
            stageLabel: 'Checked by signature',
            confirmLabel: 'I confirm this signature and the inspected delivery quantities.',
            submitText: 'Confirm & Record Check'
        });

        if (!sig) {
            return;
        }

        drBusy = true;
        setDrStatusMessage(root, `Recording supplier delivery check for ${formatPO(po.POID)}...`);

        try {
            const result = await invoke('ReceivingRecordDR', {
                poID: String(po.POID),
                delivered: String(delivered),
                accepted: String(accepted),
                rejected: String(rejected),
                notes,
                signature: sig.signature,
                confirmed: 'true'
            });

            form.reset();
            if (form.elements.rejected) form.elements.rejected.value = '0';
            const refInput = root.querySelector('#drDeliveryReference');
            if (refInput) refInput.value = 'Generated when saved';

            const refMsg = result?.DeliveryReference ? ` (${result.DeliveryReference})` : '';
            const msg = (result?.Message || 'Supplier delivery check recorded.') + refMsg;
            setDrStatusMessage(root, msg);
            showToast('success', msg);
            await reloadAll(root);
        } catch (error) {
            setDrStatusMessage(root, error.message);
            showToast('error', error.message);
        } finally {
            drBusy = false;
        }
    });
}

function prepareReplacementForm(root, record, po) {
    const form = root.querySelector('#drCheckForm');
    const select = root.querySelector('#drCheckPO');
    if (!form || !select || !po) {
        return;
    }

    select.value = String(po.POID);
    const refInput = root.querySelector('#drDeliveryReference');
    if (refInput) refInput.value = 'Generated when saved';

    const qty = Math.min(Number(record.QuantityRejected || 0), Number(po.OutstandingQuantity || 0)) || po.OutstandingQuantity;
    form.elements.delivered.value = String(qty);
    form.elements.accepted.value = String(qty);
    form.elements.rejected.value = '0';
    form.elements.notes.value = `Replacement for ${record.SupplierDRNumber || formatDR(record.DRID)}.`;

    updateDeliveryCheckHint(root);
    form.scrollIntoView({ behavior: 'smooth', block: 'center' });
    form.elements.delivered.focus({ preventScroll: true });
}

async function markReplacementSent(root, drID) {
    if (drBusy) return;
    drBusy = true;
    try {
        const res = await invoke('ReceivingReplacementSent', { drID: String(drID) });
        const msg = res?.Message || 'Supplier replacement request recorded.';
        setDrStatusMessage(root, msg);
        showToast('success', msg);
        await reloadAll(root);
    } catch (error) {
        showToast('error', error.message);
    } finally {
        drBusy = false;
    }
}

async function printReturnSlip(root, drID) {
    try {
        const result = await invoke('ReceivingReturnSlipPrint', { drID: String(drID) });
        const slip = result?.slip;
        if (!slip || !slip.header) {
            throw new Error('The delivery receipt could not be found.');
        }

        await printDocument(buildReturnSlipDocument(
            slip.header,
            slip.items || [],
            slip.signatures || []
        ));
    } catch (error) {
        showToast('error', error.message || 'Unable to print the return slip.');
    }
}

function buildReturnSlipDocument(header, items, signatures = []) {
    const totals = items.reduce(
        (sum, item) => ({
            delivered: sum.delivered + Number(item.QuantityDelivered || 0),
            accepted: sum.accepted + Number(item.QuantityAccepted || 0),
            rejected: sum.rejected + Number(item.QuantityRejected || 0)
        }),
        { delivered: 0, accepted: 0, rejected: 0 }
    );

    const contact = [header.SupplierContact, header.SupplierPhone, header.SupplierEmail].filter(Boolean).join(' \u00b7 ');

    return {
        title: 'RETURN SLIP',
        code: 'RS-' + pad(header.DRID),
        codeLabel: 'Slip No.',
        status: header.Status,
        salonName: header.SalonName,
        salonTagline: header.SalonTagline,
        meta: [
            { label: 'Delivery date', value: formatPrintDate(header.DeliveryDate) },
            { label: 'Supplier DR', value: header.SupplierDRNumber },
            { label: 'Purchase order', value: formatPO(header.POID) },
            { label: 'PO status', value: header.POStatus },
            { label: 'Replenishment', value: formatRepF(header.RepFID) },
            { label: 'Recorded by', value: header.RecordedByName }
        ],
        parties: [
            {
                title: 'Return to supplier',
                lines: [
                    header.SupplierName,
                    header.SupplierCode ? 'Supplier code: ' + header.SupplierCode : '',
                    contact,
                    header.SupplierAddress
                ]
            },
            {
                title: 'Return reference',
                lines: [
                    'Original PO: ' + formatPO(header.POID),
                    header.OriginRequisitionID
                        ? 'Origin requisition: ' + formatRF(header.OriginRequisitionID)
                        : 'Stock replenishment',
                    'Outstanding on PO: ' + header.OutstandingQuantity
                ]
            }
        ],
        sections: [
            {
                type: 'table',
                title: 'Returned items',
                columns: [
                    { label: '#', align: 'center' },
                    { label: 'Item code' },
                    { label: 'Description' },
                    { label: 'Unit' },
                    { label: 'Delivered', align: 'right' },
                    { label: 'Accepted', align: 'right' },
                    { label: 'Rejected', align: 'right' },
                    { label: 'Remarks' }
                ],
                rows: items.map((item, index) => [
                    index + 1,
                    item.ItemCode,
                    item.ItemName,
                    item.UnitDisplay || formatUnit(item.UnitOfMeasure, item.ContentSize),
                    item.QuantityDelivered,
                    item.QuantityAccepted,
                    item.QuantityRejected,
                    item.Remarks
                ]),
                foot: [[
                    { text: 'Total', colSpan: 4, align: 'right' },
                    { text: totals.delivered, align: 'right' },
                    { text: totals.accepted, align: 'right' },
                    { text: totals.rejected, align: 'right' },
                    { text: '' }
                ]]
            }
        ],
        notes: [
            header.Notes ? { label: 'Inspection notes:', value: header.Notes } : null,
            header.ReplacementRequestedAt
                ? { label: 'Replacement requested:', value: formatPrintDate(header.ReplacementRequestedAt, true) }
                : null
        ].filter(Boolean),
        signatures: [
            toPrintSignatureBlock(findStageSignature(signatures, 'Recorded'), 'Recorded by', header.RecordedByName),
            { name: ' ', label: 'Supplier representative' },
            toPrintSignatureBlock(findStageSignature(signatures, 'Approved'), 'Approved by', ' ')
        ]
    };
}

function promptAndSendReplacementEmail(root, receipt, po) {
    if (root.querySelector('.purchasing-remove-dialog')) {
        return;
    }

    const recipient = String(po.SupplierEmail || receipt.SupplierEmail || '').trim();
    const poCode = formatPO(po.POID);
    const drCode = receipt.SupplierDRNumber || formatDR(receipt.DRID);
    const replacementQty = Math.max(
        0,
        Math.min(Number(receipt.QuantityRejected || 0), Number(po.OutstandingQuantity || 0))
    );

    const defaultSubject = `Replacement Request: ${poCode} \u2014 ${po.ItemName}`;
    const defaultBody = [
        `Dear ${po.SupplierName || 'Supplier'},`,
        '',
        `We are requesting a replacement for the rejected item(s) under ${poCode}.`,
        '',
        `Item: ${po.ItemName}`,
        `Delivery Reference: ${drCode}`,
        `Replacement Quantity Needed: ${replacementQty} unit(s)`,
        `Discrepancy / Inspection Notes: ${receipt.Notes || 'Rejected upon delivery inspection.'}`,
        '',
        'Kindly confirm the earliest schedule for the replacement delivery.',
        '',
        'Thank you.'
    ].join('\n');

    const dialog = document.createElement('dialog');
    dialog.className = 'purchasing-remove-dialog purchasing-draft-dialog';

    const content = document.createElement('div');
    content.className = 'purchasing-remove-content';

    const heading = document.createElement('h3');
    heading.textContent = `Replacement Email Draft \u2014 ${poCode}`;

    const intro = document.createElement('p');
    intro.textContent = 'Review or customize the email draft below before sending to the supplier.';

    content.append(heading, intro);

    if (recipient) {
        const recipientBox = document.createElement('span');
        recipientBox.className = 'purchasing-email-recipient';
        recipientBox.textContent = `To: ${po.SupplierName || 'Supplier'} <${recipient}>`;
        content.appendChild(recipientBox);
    } else {
        const warningBox = document.createElement('div');
        warningBox.className = 'purchasing-email-warning';
        warningBox.textContent = 'This supplier has no email address on file. Update the supplier record under Suppliers before sending.';
        content.appendChild(warningBox);
    }

    const fields = document.createElement('div');
    fields.className = 'purchasing-draft-fields';

    const subjectLabel = document.createElement('label');
    subjectLabel.textContent = 'Subject';
    const subjectInput = document.createElement('input');
    subjectInput.type = 'text';
    subjectInput.maxLength = 250;
    subjectInput.value = defaultSubject;
    subjectLabel.appendChild(subjectInput);

    const bodyLabel = document.createElement('label');
    bodyLabel.textContent = 'Message Draft';
    const bodyInput = document.createElement('textarea');
    bodyInput.rows = 8;
    bodyInput.maxLength = 4000;
    bodyInput.value = defaultBody;
    bodyLabel.appendChild(bodyInput);

    fields.append(subjectLabel, bodyLabel);
    content.appendChild(fields);

    const actions = document.createElement('div');
    actions.className = 'purchasing-remove-actions';

    const cancelBtn = document.createElement('button');
    cancelBtn.type = 'button';
    cancelBtn.className = 'btn btn--ghost';
    cancelBtn.textContent = 'Cancel';
    cancelBtn.addEventListener('click', () => dialog.close());

    const sendBtn = document.createElement('button');
    sendBtn.type = 'button';
    sendBtn.className = 'btn btn--primary';
    sendBtn.textContent = 'Send Email';
    sendBtn.disabled = !recipient;

    sendBtn.addEventListener('click', async () => {
        const draftSubject = subjectInput.value.trim();
        const draftBody = bodyInput.value.trim();
        if (!draftSubject) {
            subjectInput.focus();
            showToast('error', 'Please enter an email subject.');
            return;
        }
        if (!draftBody) {
            bodyInput.focus();
            showToast('error', 'Please enter the replacement message before sending.');
            return;
        }

        sendBtn.disabled = true;
        dialog.close();
        dialog.remove();

        drBusy = true;
        setDrStatusMessage(root, `Sending replacement request for ${poCode} to ${recipient}...`);

        try {
            const res = await invoke('ReceivingSendReplacementEmail', {
                poID: String(po.POID),
                drID: String(receipt.DRID),
                replacementQty: String(replacementQty),
                deliveryReference: drCode,
                subject: draftSubject,
                body: draftBody
            });
            const msg = res?.Message || `Replacement request for ${poCode} was emailed to ${recipient}.`;
            setDrStatusMessage(root, msg);
            showToast('success', msg);
            await reloadAll(root);
        } catch (error) {
            setDrStatusMessage(root, error.message);
            showToast('error', error.message || `Unable to send replacement email for ${poCode}.`);
        } finally {
            drBusy = false;
        }
    });

    dialog.addEventListener('close', () => dialog.remove(), { once: true });

    actions.append(cancelBtn, sendBtn);
    content.appendChild(actions);
    dialog.appendChild(content);
    root.appendChild(dialog);
    dialog.showModal();
    if (recipient) sendBtn.focus(); else cancelBtn.focus();
}

/**
 * Kani nga render kay para sa checked DR queue: accepted supplier
 * deliveries gikan sa Purchasing nga wala pa na-add sa stock.
 */
function renderCheckedDRTable(root) {
    const body = root.querySelector('#checkedDRTableBody');
    if (!body) {
        return;
    }

    if (checkedDRsData.length === 0) {
        body.innerHTML = '<tr><td colspan="7" class="data-table__empty">' +
            'No checked deliveries are waiting to be received.</td></tr>';
        paginateTable(root.querySelector('#checkedDRTable'), { pageSize: 10, resetPage: true });
        return;
    }

    const canManage = hasPermission('receiving.manage');

    body.innerHTML = '';
    checkedDRsData.forEach((record) => {
        const row = document.createElement('tr');
        row.setAttribute('data-drid', record.DRID);

        const cells = [
            'DR-' + String(record.DRID).padStart(4, '0'),
            'PO-' + String(record.POID).padStart(4, '0'),
            record.SupplierDRNumber || '\u2014',
            record.ItemName + ' (' + record.ItemCode + ')' +
                (record.UnitOfMeasure ? ' \u00b7 ' + formatUnit(record.UnitOfMeasure, record.ContentSize) : ''),
            String(record.QuantityAccepted),
            formatDate(record.DeliveryDate)
        ];
        cells.forEach((value) => {
            const cell = document.createElement('td');
            cell.textContent = value;
            row.appendChild(cell);
        });

        // Kani nga action kay nag-open sa confirm modal (custom, walay
        // native confirm) para ma-receive ang accepted quantity.
        const actionsCell = document.createElement('td');
        if (canManage) {
            const receiveButton = document.createElement('button');
            receiveButton.type = 'button';
            receiveButton.className = 'btn btn--sm btn-action--receive';
            receiveButton.textContent = 'Receive';
            receiveButton.addEventListener('click', () => openCheckedDRModal(root, record));
            actionsCell.appendChild(receiveButton);
        } else {
            actionsCell.textContent = '\u2014';
        }
        row.appendChild(actionsCell);
        body.appendChild(row);
    });

    paginateTable(root.querySelector('#checkedDRTable'), { pageSize: 10 });
}

/**
 * Kani nga render kay para sa receiving history table.
 */
function renderHistoryTable(root) {
    const body = root.querySelector('#historyTableBody');
    if (!body) {
        return;
    }

    if (historyData.length === 0) {
        body.innerHTML = '<tr><td colspan="9" class="data-table__empty">No receipts recorded yet.</td></tr>';
        return;
    }

    body.innerHTML = '';
    historyData.forEach((record) => {
        const row = document.createElement('tr');
        if (record.Reference) {
            row.dataset.reference = record.Reference;
        }
        const balanceText = record.PreviousQuantity + ' \u2192 ' + record.NewQuantity;
        const cells = [
            formatDate(record.TransactionDate, true),
            record.ItemName + ' (' + record.ItemCode + ')',
            '+' + record.QuantityChange,
            balanceText,
            record.Reference || '\u2014',
            record.Source || '\u2014',
            record.UserName || '\u2014',
            record.Remarks || ''
        ];
        cells.forEach((value) => {
            const cell = document.createElement('td');
            cell.textContent = value;
            row.appendChild(cell);
        });

        // Kani nga Print RR kay on-demand ra; ang Received ug Checked
        // signatures kay by-process na nga gi-capture sa Receiving ug Purchasing.
        const actionCell = document.createElement('td');
        const printButton = document.createElement('button');
        printButton.type = 'button';
        printButton.className = 'btn btn--secondary btn--sm';
        printButton.textContent = 'Print RR';
        printButton.addEventListener('click', () => {
            printReceivingReport(root, record.LogID);
        });
        actionCell.appendChild(printButton);

        row.appendChild(actionCell);

        body.appendChild(row);
    });

    paginateTable(root.querySelector('#historyTable'), { pageSize: 10 });
}

// Kani nga function kay nag-print sa real Receiving Report on-demand.
// Usa ra ka DB call, ug ang shared print engine ang nag-layout.
async function printReceivingReport(root, inventoryLogID) {
    try {
        const result = await invoke(
            'ReceivingPrint',
            { inventoryLogID }
        );

        const receipt = result?.receipt;

        if (!receipt) {
            throw new Error(
                'The receiving record could not be found.'
            );
        }

        await printDocument(buildReceivingReport(receipt));
    } catch (error) {
        showToast(
            'error',
            error.message || 'Unable to print the receiving report.'
        );
    }
}

function buildReceivingReport(receipt) {
    const supplierLines = receipt.SupplierName
        ? [
            receipt.SupplierName,
            receipt.SupplierDRNumber
                ? 'Supplier DR: ' + receipt.SupplierDRNumber
                : '',
            receipt.POID
                ? 'Purchase order: PO-' + pad(receipt.POID)
                : '',
            receipt.POStatus
                ? 'PO status: ' + receipt.POStatus
                : ''
        ]
        : [];

    return {
        title: 'RECEIVING REPORT',
        code: receipt.ReferenceDisplay
            || 'RR-' + pad(receipt.InventoryLogID),
        codeLabel: 'Report No.',
        status: receipt.RepFStatus
            || receipt.POStatus
            || 'Recorded',
        salonName: receipt.SalonName,
        salonTagline: receipt.SalonTagline,

        meta: [
            {
                label: 'Received date',
                value: formatPrintDate(receipt.TransactionDate, true)
            },
            {
                label: 'Item',
                value: receipt.ItemCode + ' \u2014 ' + receipt.ItemName
            },
            {
                label: 'Category',
                value: receipt.CategoryName
            },
            {
                label: 'Received by',
                value: receipt.ReceivedByName
            },
            {
                label: 'Reference',
                value: receipt.ReferenceDisplay
            },
            {
                label: 'Source',
                value: receipt.SourceDisplay
            }
        ],

        parties: [
            supplierLines.length > 0
                ? {
                    title: 'Received from',
                    lines: supplierLines
                }
                : null,
            {
                title: 'Stock effect',
                lines: [
                    'Previous quantity: ' + receipt.PreviousQuantity,
                    'Quantity received: +' + receipt.QuantityChange,
                    'New quantity: ' + receipt.NewQuantity,
                    'On hand now: ' + receipt.QuantityOnHand
                ]
            }
        ],

        sections: [
            {
                type: 'table',
                title: 'Received item',
                columns: [
                    { label: '#', align: 'center' },
                    { label: 'Item code' },
                    { label: 'Description' },
                    { label: 'Unit' },
                    {
                        label: 'Qty in',
                        align: 'right'
                    },
                    {
                        label: 'Previous',
                        align: 'right'
                    },
                    {
                        label: 'New balance',
                        align: 'right'
                    }
                ],
                rows: [[
                    1,
                    receipt.ItemCode,
                    receipt.ItemName,
                    receipt.UnitDisplay || formatUnit(receipt.UnitOfMeasure, receipt.ContentSize),
                    receipt.QuantityChange,
                    receipt.PreviousQuantity,
                    receipt.NewQuantity
                ]],
                foot: [[
                    {
                        text: 'Total received',
                        colSpan: 4,
                        align: 'right'
                    },
                    {
                        text: receipt.QuantityChange,
                        align: 'right'
                    },
                    {
                        text: receipt.PreviousQuantity,
                        align: 'right'
                    },
                    {
                        text: receipt.NewQuantity,
                        align: 'right'
                    }
                ]]
            },
            {
                type: 'kv',
                title: 'Replenishment context',
                items: [
                    {
                        label: 'RepF',
                        value: receipt.RepFID
                            ? 'RepF-' + pad(receipt.RepFID)
                            : null
                    },
                    {
                        label: 'RepF status',
                        value: receipt.RepFStatus
                    },
                    {
                        label: 'Needed',
                        value: receipt.QuantityNeeded
                    },
                    {
                        label: 'Received so far',
                        value: receipt.QuantityReceived
                    },
                    {
                        label: 'Origin requisition',
                        value: receipt.OriginRequisitionID
                            ? formatRF(receipt.OriginRequisitionID)
                            : null
                    },
                    {
                        label: 'Available now',
                        value: receipt.QuantityAvailable
                    }
                ]
            }
        ],

        notes: [
            receipt.Remarks
                ? {
                    label: 'Receiving remarks:',
                    value: receipt.Remarks
                }
                : null,
            receipt.DeliveryNotes
                ? {
                    label: 'Delivery notes:',
                    value: receipt.DeliveryNotes
                }
                : null
        ].filter(Boolean),

        signatures: [
            toPrintSignatureBlock(
                findStageSignature(receipt.Signatures, 'Received'),
                'Received by',
                receipt.ReceivedByName
            ),
            toPrintSignatureBlock(
                findStageSignature(receipt.Signatures, 'Checked'),
                'Checked by',
                ' '
            ),
            toPrintSignatureBlock(
                findStageSignature(receipt.Signatures, 'Approved'),
                'Approved by',
                ' '
            )
        ]
    };
}

/**
 * Kani nga modal kay para sa pag-record sa receipt.
 * Ang repF parameter kay nullable: kung naa, fixed ang item sa RepF
 * (RefP mode); kung null, item dropdown ang gamiton (manual receipt).
 */
function openReceiveModal(root, repF, preselectItemID) {
    modalRepF = repF;

    const itemField = root.querySelector('#fieldReceiveItem');
    const itemInfo = root.querySelector('#receiveItemInfo');
    const sourceInfo = root.querySelector('#receiveSourceInfo');
    const quantityInput = root.querySelector('#txtReceiveQuantity');
    const remarksInput = root.querySelector('#txtReceiveRemarks');
    const errorSpan = root.querySelector('#errorReceiveQuantity');

    if (repF) {
        // Kani nga RepF mode kay fixed ang item: gikan sa pending queue.
        // Kani nga remaining kay para sa partial receive tracking.
        const remaining = repF.QuantityNeeded - (repF.QuantityReceived || 0);

        itemField.classList.add('u-hidden');
        itemInfo.classList.remove('u-hidden');
        itemInfo.textContent = repF.ItemName + ' (' + repF.ItemCode + ') \u2014 remaining ' +
            remaining + ' of ' + repF.QuantityNeeded + ' ' +
            formatUnit(repF.UnitOfMeasure, repF.ContentSize) +
            ((repF.QuantityReceived || 0) > 0
                ? ' (received ' + repF.QuantityReceived + ' so far)'
                : '');
        sourceInfo.textContent = 'Replenishment request RefP-' +
            String(repF.RepFID).padStart(4, '0') + ' \u00b7 generated ' +
            formatDate(repF.DateGenerated);
        quantityInput.value = String(remaining);
    } else {
        // Kani nga manual mode kay para sa receipts nga walay RepF reference.
        itemField.classList.remove('u-hidden');
        itemInfo.classList.add('u-hidden');
        sourceInfo.textContent = 'Direct receipt without a replenishment reference.';

        const select = root.querySelector('#selReceiveItem');
        select.innerHTML = '';
        itemsData.forEach((item) => {
            const option = document.createElement('option');
            option.value = item.ItemID;
            const unitTxt = formatUnit(item.UnitOfMeasure, item.ContentSize);
            option.textContent = `${item.ItemName} (${item.ItemCode} \u00b7 ${unitTxt}) \u2014 on hand: ${item.QuantityOnHand}`;
            select.appendChild(option);
        });
        if (preselectItemID) {
            select.value = String(preselectItemID);
        }
    }

    remarksInput.value = '';
    errorSpan.textContent = '';
    receiveSignaturePad?.clear();
    const chk = root.querySelector('#chkConfirmReceiveSignature');
    if (chk) chk.checked = false;
    const errSig = root.querySelector('#errorReceiveSignature');
    if (errSig) errSig.textContent = '';
    const submitBtn = root.querySelector('#btnSubmitReceive');
    if (submitBtn) submitBtn.disabled = true;
    root.querySelector('#receiveModal').classList.remove('u-hidden');
}

/**
 * Kani nga modal kay nag-confirm sa pag-receive sa checked DR.
 * Ang accepted quantity (gikan sa supplier check) na ang gamiton.
 */
function openCheckedDRModal(root, record) {
    selectedDRID = record.DRID;

    root.querySelector('#checkedDRInfo').textContent =
        record.ItemName + ' (' + record.ItemCode + ') \u2014 accepted ' +
        record.QuantityAccepted + ' ' +
        (record.UnitOfMeasure ? formatUnit(record.UnitOfMeasure, record.ContentSize) : 'unit(s)') +
        ' from PO-' +
        String(record.POID).padStart(4, '0') +
        (record.SupplierDRNumber ? ' (Supplier DR: ' + record.SupplierDRNumber + ')' : '') +
        ' \u00b7 delivered ' + formatDate(record.DeliveryDate);

    root.querySelector('#checkedDRNotes').textContent = record.Notes
        ? 'Notes: ' + record.Notes
        : 'No supplier notes were recorded.';

    checkedDRSignaturePad?.clear();
    const chk = root.querySelector('#chkConfirmCheckedDRSignature');
    if (chk) chk.checked = false;
    const errSig = root.querySelector('#errorCheckedDRSignature');
    if (errSig) errSig.textContent = '';
    const btn = root.querySelector('#btnConfirmCheckedDR');
    if (btn) btn.disabled = true;

    root.querySelector('#checkedDRModal').classList.remove('u-hidden');
}

/**
 * Kani nga wiring kay para sa checked DR confirmation modal uban sa signature.
 */
function wireCheckedDRForm(root) {
    const chk = root.querySelector('#chkConfirmCheckedDRSignature');
    const errSig = root.querySelector('#errorCheckedDRSignature');
    const confirmBtn = root.querySelector('#btnConfirmCheckedDR');

    const syncBtn = () => {
        if (confirmBtn) {
            confirmBtn.disabled = !(checkedDRSignaturePad?.hasSignature() && chk?.checked);
        }
    };

    checkedDRSignaturePad = createSignaturePad(
        root.querySelector('#checkedDRSignaturePad'),
        {
            onChange: (signed) => {
                if (signed && errSig) errSig.textContent = '';
                syncBtn();
            }
        }
    );

    chk?.addEventListener('change', () => {
        if (chk.checked && errSig) errSig.textContent = '';
        syncBtn();
    });

    root.querySelector('#btnClearCheckedDRSignature')?.addEventListener('click', () => {
        checkedDRSignaturePad?.clear();
        syncBtn();
    });

    confirmBtn?.addEventListener('click', async () => {
        if (!selectedDRID) {
            return;
        }

        if (!checkedDRSignaturePad?.hasSignature()) {
            if (errSig) errSig.textContent = 'Please draw your signature first.';
            return;
        }
        if (!chk?.checked) {
            if (errSig) errSig.textContent = 'Please confirm your signature before receiving.';
            return;
        }

        confirmBtn.disabled = true;

        try {
            await invoke('ReceivingCheckedDR', {
                drid: String(selectedDRID),
                signature: checkedDRSignaturePad.toDataURL(),
                confirmed: 'true'
            });
            showToast('success', 'The checked delivery was received, signed, and stock was updated.');
            root.querySelector('#checkedDRModal').classList.add('u-hidden');
            selectedDRID = null;
            await reloadAll(root);
        } catch (error) {
            showToast('error', error.message);
            syncBtn();
        }
    });
}

/**
 * Kani nga wiring kay para sa modal close buttons ug overlay click.
 */
function wireModalClosers(root) {
    [['#btnCloseReceiveModal', '#receiveModal'], ['#btnCancelReceive', '#receiveModal'],
    ['#btnCloseCheckedDR', '#checkedDRModal'], ['#btnCancelCheckedDR', '#checkedDRModal']]
        .forEach(([buttonSelector, modalSelector]) => {
            root.querySelector(buttonSelector)?.addEventListener('click', () => {
                root.querySelector(modalSelector).classList.add('u-hidden');
            });
        });

    root.querySelector('#receiveModal')?.addEventListener('click', (event) => {
        if (event.target === root.querySelector('#receiveModal')) {
            root.querySelector('#receiveModal').classList.add('u-hidden');
        }
    });

    root.querySelector('#checkedDRModal')?.addEventListener('click', (event) => {
        if (event.target === root.querySelector('#checkedDRModal')) {
            root.querySelector('#checkedDRModal').classList.add('u-hidden');
        }
    });
}

/**
 * Kani nga submit kay nagdala sa receipt sa shared receive engine:
 * increase stock + Stock In log (RR-/RefP-) + RepF Processed +
 * allocation sa mga naghuwat nga reservations - tanan sa backend.
 */
function wireReceiveForm(root) {
    const chk = root.querySelector('#chkConfirmReceiveSignature');
    const errSig = root.querySelector('#errorReceiveSignature');
    const submitBtn = root.querySelector('#btnSubmitReceive');

    const syncBtn = () => {
        if (submitBtn) {
            submitBtn.disabled = !(receiveSignaturePad?.hasSignature() && chk?.checked);
        }
    };

    receiveSignaturePad = createSignaturePad(
        root.querySelector('#receiveSignaturePad'),
        {
            onChange: (signed) => {
                if (signed && errSig) errSig.textContent = '';
                syncBtn();
            }
        }
    );

    chk?.addEventListener('change', () => {
        if (chk.checked && errSig) errSig.textContent = '';
        syncBtn();
    });

    root.querySelector('#btnClearReceiveSignature')?.addEventListener('click', () => {
        receiveSignaturePad?.clear();
        syncBtn();
    });

    root.querySelector('#receiveForm')?.addEventListener('submit', async (event) => {
        event.preventDefault();

        const itemID = modalRepF
            ? modalRepF.ItemID
            : Number(root.querySelector('#selReceiveItem').value);
        const quantity = parseInt(root.querySelector('#txtReceiveQuantity').value, 10);
        const errorSpan = root.querySelector('#errorReceiveQuantity');

        if (!itemID) {
            showToast('error', 'A valid item is required.');
            return;
        }
        if (!quantity || quantity <= 0) {
            errorSpan.textContent = 'The quantity must be greater than zero.';
            return;
        }

        // Kani nga cap kay para sa partial receive: dili molapas ang
        // nadawat sa remaining needed sa RepF (same guard sa backend).
        if (modalRepF) {
            const remaining = modalRepF.QuantityNeeded - (modalRepF.QuantityReceived || 0);
            if (quantity > remaining) {
                errorSpan.textContent =
                    'The quantity cannot exceed the remaining needed quantity (' +
                    remaining + ').';
                return;
            }
        }
        errorSpan.textContent = '';

        if (!receiveSignaturePad?.hasSignature()) {
            if (errSig) errSig.textContent = 'Please draw your signature before saving.';
            return;
        }
        if (!chk?.checked) {
            if (errSig) errSig.textContent = 'Please confirm your signature before saving.';
            return;
        }

        if (submitBtn) submitBtn.disabled = true;

        try {
            await invoke('ReceivingSubmit', {
                itemID: String(itemID),
                quantityReceived: String(quantity),
                repFID: modalRepF ? String(modalRepF.RepFID) : '',
                remarks: root.querySelector('#txtReceiveRemarks').value.trim(),
                signature: receiveSignaturePad.toDataURL(),
                confirmed: 'true'
            });
            showToast('success', 'The receipt was recorded, signed, and waiting requests were allocated.');
            root.querySelector('#receiveModal').classList.add('u-hidden');
            await reloadAll(root);
        } catch (error) {
            showToast('error', error.message);
            syncBtn();
        }
    });
}

/**
 * Kani nga helper nag-format sa date para sa display (/Date(ticks)/ format).
 */
function formatDate(value, withTime) {
    if (!value) {
        return '\u2014';
    }

    let date;
    if (typeof value === 'string') {
        const ticksMatch = value.match(/^\\?\/Date\((-?\d+)(?:[+-]\d{4})?\)\\?\/$/);
        date = ticksMatch ? new Date(Number(ticksMatch[1])) : new Date(value);
    } else if (typeof value === 'number') {
        date = new Date(value);
    } else {
        date = new Date(value);
    }

    if (!date || isNaN(date.getTime())) {
        return '\u2014';
    }

    const datePart = date.toLocaleDateString('en-US', {
        year: 'numeric', month: 'short', day: 'numeric'
    });
    if (!withTime) {
        return datePart;
    }
    return datePart + ' \u00b7 ' + date.toLocaleTimeString('en-US', {
        hour: 'numeric', minute: '2-digit'
    });
}

/**
 * Kani nga destroy kay nag-tangtang sa listeners sa receiving page.
 */
export function destroy() {
    refreshHandler = null;
    drBusy = false;
    dispatchedPOsData = [];
    deliveryChecksData = [];
    modalRepF = null;
    selectedDRID = null;
    receiveSignaturePad = null;
    checkedDRSignaturePad = null;
}
