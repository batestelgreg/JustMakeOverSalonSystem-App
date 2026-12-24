/**
 * Shared paginated table component and progressive table pagination helper.
 * Standardizes maximum 10 rows per page across every panel, displaying
 * pagination controls only when records exceed the page size.
 */

const DEFAULT_PAGE_SIZE = 10;
const paginationStateMap = new WeakMap();

/**
 * Build a table inside a container from column/row definitions (max 10 rows per page).
 * @param {HTMLElement} container
 * @param {object} config
 */
export function renderTable(container, config) {
    const { columns, rows, emptyMessage, pageSize = DEFAULT_PAGE_SIZE, page = 1 } = config;

    container.classList.add('data-table');
    container.innerHTML = '';

    if (!rows || rows.length === 0) {
        const empty = document.createElement('div');
        empty.className = 'data-table__empty';
        empty.textContent = emptyMessage || 'No records to display.';
        container.appendChild(empty);
        return;
    }

    const table = document.createElement('table');

    const thead = document.createElement('thead');
    const headerRow = document.createElement('tr');
    columns.forEach((column) => {
        const th = document.createElement('th');
        th.textContent = column.label;
        headerRow.appendChild(th);
    });
    thead.appendChild(headerRow);
    table.appendChild(thead);

    const tbody = document.createElement('tbody');
    const totalPages = Math.max(1, Math.ceil(rows.length / pageSize));
    const safePage = Math.min(Math.max(1, page), totalPages);
    const pageRows = rows.slice((safePage - 1) * pageSize, safePage * pageSize);

    pageRows.forEach((row) => {
        const tr = document.createElement('tr');
        columns.forEach((column) => {
            const td = document.createElement('td');
            if (typeof column.render === 'function') {
                td.appendChild(column.render(row));
            } else {
                td.textContent = row[column.field] ?? '';
            }
            tr.appendChild(td);
        });
        tbody.appendChild(tr);
    });

    table.appendChild(tbody);
    container.appendChild(table);

    if (rows.length > pageSize) {
        const bar = buildPaginationBar(
            safePage,
            totalPages,
            rows.length,
            pageSize,
            (nextPage) => renderTable(container, { ...config, page: nextPage })
        );
        container.appendChild(bar);
    }
}

/**
 * Paginate any existing HTML <table> or <tbody> to max 10 rows per page.
 * Controls appear automatically only when row count exceeds pageSize.
 *
 * @param {HTMLElement|null} target - A <table> or <tbody> element.
 * @param {object} [options]
 * @param {number} [options.pageSize=10]
 * @param {boolean} [options.resetPage=false]
 * @param {number} [options.page]
 * @param {string} [options.rowSelector] - Optional selector to treat only matching rows as data rows.
 * @param {boolean} [options.preserveGroups=false] - Keep group headers/subtotals synchronized in grouped tables.
 */
export function paginateTable(target, options = {}) {
    if (!target) {
        return;
    }

    const table = target.tagName === 'TABLE' ? target : target.closest('table');
    const tbody = target.tagName === 'TBODY' ? target : table?.tBodies?.[0] || table?.querySelector('tbody');
    if (!table || !tbody) {
        return;
    }

    const pageSize = Number(options.pageSize) > 0 ? Number(options.pageSize) : DEFAULT_PAGE_SIZE;
    const prevState = paginationStateMap.get(table) || { page: 1, pageSize, footer: null };
    const existingRows = Array.from(tbody.rows);
    const dataRows = existingRows.filter((tr) => {
        if (tr.querySelector('.data-table__empty') || tr.cells.length === 1 && tr.cells[0]?.colSpan > 1 && tr.textContent.trim().startsWith('No ')) {
            return false;
        }
        if (options.rowSelector) {
            return tr.matches(options.rowSelector);
        }
        return !tr.classList.contains('report-group-header') && !tr.classList.contains('report-group-subtotal');
    });

    const hostContainer = table.closest('.data-table')
        || table.closest('.purchasing-table-wrapper')
        || table.closest('.table-responsive')
        || table.parentElement;

    if (prevState.footer && prevState.footer.isConnected) {
        prevState.footer.remove();
    }

    // Clear hidden classes on all rows when <= pageSize or empty.
    existingRows.forEach((tr) => tr.classList.remove('u-paginated-hidden'));

    if (dataRows.length <= pageSize) {
        paginationStateMap.set(table, { page: 1, pageSize, footer: null, options });
        return;
    }

    const totalPages = Math.max(1, Math.ceil(dataRows.length / pageSize));
    let requestedPage = options.resetPage
        ? 1
        : Number.isFinite(Number(options.page))
            ? Number(options.page)
            : prevState.page || 1;
    const safePage = Math.min(Math.max(1, requestedPage), totalPages);
    const startIdx = (safePage - 1) * pageSize;
    const endIdx = startIdx + pageSize;
    const visibleDataSet = new Set(dataRows.slice(startIdx, endIdx));

    // Apply row visibility. If grouped rows exist, keep group header/subtotal only when its group has visible items.
    const hasGroups = existingRows.some((tr) => tr.classList.contains('report-group-header'));
    if (hasGroups) {
        let currentHeader = null;
        let currentGroupHasVisible = false;
        existingRows.forEach((tr) => {
            if (tr.classList.contains('report-group-header')) {
                if (currentHeader && !currentGroupHasVisible) {
                    currentHeader.classList.add('u-paginated-hidden');
                }
                currentHeader = tr;
                currentGroupHasVisible = false;
            } else if (tr.classList.contains('report-group-subtotal')) {
                if (!currentGroupHasVisible) {
                    tr.classList.add('u-paginated-hidden');
                }
                if (currentHeader && !currentGroupHasVisible) {
                    currentHeader.classList.add('u-paginated-hidden');
                }
                currentHeader = null;
            } else if (dataRows.includes(tr)) {
                const isVisible = visibleDataSet.has(tr);
                tr.classList.toggle('u-paginated-hidden', !isVisible);
                if (isVisible) {
                    currentGroupHasVisible = true;
                }
            }
        });
        if (currentHeader && !currentGroupHasVisible) {
            currentHeader.classList.add('u-paginated-hidden');
        }
    } else {
        existingRows.forEach((tr) => {
            if (dataRows.includes(tr)) {
                tr.classList.toggle('u-paginated-hidden', !visibleDataSet.has(tr));
            }
        });
    }

    const footer = buildPaginationBar(
        safePage,
        totalPages,
        dataRows.length,
        pageSize,
        (nextPage) => paginateTable(table, { ...options, page: nextPage, resetPage: false })
    );

    if (hostContainer && hostContainer.parentElement) {
        hostContainer.classList.add('data-table--paginated');
        hostContainer.insertAdjacentElement('afterend', footer);
    } else {
        table.insertAdjacentElement('afterend', footer);
    }

    paginationStateMap.set(table, { page: safePage, pageSize, footer, options });
}

/**
 * Jump to whichever page holds the given table row (used when notification redirect highlights a row).
 * @param {HTMLElement|null} rowElement
 */
export function jumpToPaginatedRow(rowElement) {
    if (!rowElement) {
        return;
    }

    const tr = rowElement.tagName === 'TR' ? rowElement : rowElement.closest('tr');
    const table = tr?.closest('table');
    const tbody = tr?.closest('tbody');
    if (!tr || !table || !tbody || !tr.classList.contains('u-paginated-hidden')) {
        return;
    }

    const state = paginationStateMap.get(table);
    if (!state) {
        return;
    }

    const dataRows = Array.from(tbody.rows).filter((r) =>
        !r.classList.contains('report-group-header')
        && !r.classList.contains('report-group-subtotal')
        && !r.querySelector('.data-table__empty')
    );

    const idx = dataRows.indexOf(tr);
    if (idx < 0) {
        return;
    }

    const targetPage = Math.floor(idx / (state.pageSize || DEFAULT_PAGE_SIZE)) + 1;
    paginateTable(table, { ...(state.options || {}), page: targetPage, resetPage: false });
}

function buildPaginationBar(safePage, totalPages, totalRows, pageSize, onPageChange) {
    const startRow = (safePage - 1) * pageSize + 1;
    const endRow = Math.min(totalRows, safePage * pageSize);

    const footer = document.createElement('div');
    footer.className = 'table-pagination';

    const info = document.createElement('span');
    info.className = 'table-pagination__info';
    info.textContent = `Showing ${startRow}\u2013${endRow} of ${totalRows} \u00b7 Page ${safePage} of ${totalPages}`;

    const controls = document.createElement('div');
    controls.className = 'table-pagination__controls';

    const createBtn = (label, targetPage, disabled, isActive = false, ariaLabel = '') => {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'btn btn--sm ' + (isActive ? 'btn--primary' : 'btn--ghost');
        btn.textContent = label;
        btn.disabled = disabled;
        if (ariaLabel) {
            btn.setAttribute('aria-label', ariaLabel);
        }
        if (isActive) {
            btn.setAttribute('aria-current', 'page');
        }
        if (!disabled && !isActive) {
            btn.addEventListener('click', () => onPageChange(targetPage));
        }
        return btn;
    };

    controls.appendChild(createBtn('Prev', safePage - 1, safePage <= 1, false, 'Previous page'));

    // Windowed page numbers (up to 5 centered around current page)
    const maxButtons = 5;
    let startPage = Math.max(1, safePage - Math.floor(maxButtons / 2));
    let endPage = Math.min(totalPages, startPage + maxButtons - 1);
    if (endPage - startPage + 1 < maxButtons) {
        startPage = Math.max(1, endPage - maxButtons + 1);
    }

    if (startPage > 1) {
        controls.appendChild(createBtn('1', 1, false, safePage === 1));
        if (startPage > 2) {
            const dots = document.createElement('span');
            dots.className = 'table-pagination__ellipsis';
            dots.textContent = '\u2026';
            controls.appendChild(dots);
        }
    }

    for (let p = startPage; p <= endPage; p++) {
        controls.appendChild(createBtn(String(p), p, false, p === safePage));
    }

    if (endPage < totalPages) {
        if (endPage < totalPages - 1) {
            const dots = document.createElement('span');
            dots.className = 'table-pagination__ellipsis';
            dots.textContent = '\u2026';
            controls.appendChild(dots);
        }
        controls.appendChild(createBtn(String(totalPages), totalPages, false, safePage === totalPages));
    }

    controls.appendChild(createBtn('Next', safePage + 1, safePage >= totalPages, false, 'Next page'));

    footer.appendChild(info);
    footer.appendChild(controls);
    return footer;
}
