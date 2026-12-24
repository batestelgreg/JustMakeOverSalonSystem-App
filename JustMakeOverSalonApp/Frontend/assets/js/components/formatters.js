/**
 * Shared canonical formatters across all frontend modules.
 * Standardizes document codes, unit+content displays, and expiration badges.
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

export function formatUnit(unitOfMeasure, contentSize) {
    const uom = String(unitOfMeasure || '').trim();
    const content = String(contentSize || '').trim();

    if (!uom && !content) {
        return '\u2014';
    }
    if (!uom) {
        return content;
    }
    if (!content) {
        return uom;
    }
    return `${uom} (${content})`;
}

export function parseAppDate(value) {
    if (!value) {
        return null;
    }
    if (value instanceof Date) {
        return Number.isNaN(value.getTime()) ? null : value;
    }
    if (typeof value === 'string') {
        const trimmed = value.trim();
        if (!trimmed) {
            return null;
        }
        const ticksMatch = trimmed.match(/^\\?\/Date\((-?\d+)(?:[+-]\d{4})?\)\\?\/$/);
        if (ticksMatch) {
            const parsed = new Date(Number(ticksMatch[1]));
            return Number.isNaN(parsed.getTime()) ? null : parsed;
        }
        const ymdMatch = trimmed.match(/^(\d{4})-(\d{2})-(\d{2})/);
        if (ymdMatch) {
            return new Date(Number(ymdMatch[1]), Number(ymdMatch[2]) - 1, Number(ymdMatch[3]));
        }
        const parsed = new Date(trimmed);
        return Number.isNaN(parsed.getTime()) ? null : parsed;
    }
    return null;
}

export function toDateInputValue(value) {
    const d = parseAppDate(value);
    if (!d) {
        return '';
    }
    const year = d.getFullYear();
    const month = String(d.getMonth() + 1).padStart(2, '0');
    const day = String(d.getDate()).padStart(2, '0');
    return `${year}-${month}-${day}`;
}

export function getExpiryInfo(value) {
    const d = parseAppDate(value);
    if (!d) {
        return {
            hasDate: false,
            isExpired: false,
            isExpiringSoon: false,
            dateText: 'N/A',
            label: 'N/A',
            statusClass: 'status-badge--muted'
        };
    }

    const now = new Date();
    const today = new Date(now.getFullYear(), now.getMonth(), now.getDate());
    const target = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    const diffDays = Math.round((target.getTime() - today.getTime()) / 86400000);
    const dateText = target.toLocaleDateString('en-US', {
        year: 'numeric',
        month: 'short',
        day: 'numeric'
    });

    if (diffDays < 0) {
        return {
            hasDate: true,
            isExpired: true,
            isExpiringSoon: false,
            dateText,
            label: `Expired \u00b7 ${dateText}`,
            statusClass: 'status-badge--danger'
        };
    }

    if (diffDays <= 30) {
        return {
            hasDate: true,
            isExpired: false,
            isExpiringSoon: true,
            dateText,
            label: `Expiring \u00b7 ${dateText}`,
            statusClass: 'status-badge--warning'
        };
    }

    return {
        hasDate: true,
        isExpired: false,
        isExpiringSoon: false,
        dateText,
        label: dateText,
        statusClass: 'status-badge--success'
    };
}
