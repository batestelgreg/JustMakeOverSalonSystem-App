/**
 * Shared canonical document code formatters across all frontend modules.
 * Standardizes requisition IDs as RF-0001..RF-0098 everywhere.
 */

export function padDocNumber(value, width = 4) {
    const num = Number(value);
    if (!Number.isFinite(num) || num <= 0) {
        return '';
    }
    const text = String(Math.trunc(num));
    return text.length >= width ? text : text.padStart(width, '0');
}

export function formatRF(requisitionID) {
    const padded = padDocNumber(requisitionID, 4);
    return padded ? 'RF-' + padded : '\u2014';
}

export function formatPO(poID) {
    const padded = padDocNumber(poID, 4);
    return padded ? 'PO-' + padded : '\u2014';
}

export function formatDR(drID) {
    const padded = padDocNumber(drID, 4);
    return padded ? 'DR-' + padded : '\u2014';
}

export function formatRepF(repFID) {
    const padded = padDocNumber(repFID, 4);
    return padded ? 'RepF-' + padded : '\u2014';
}

export function formatAR(deliveryID) {
    const padded = padDocNumber(deliveryID, 4);
    return padded ? 'AR-' + padded : '\u2014';
}
