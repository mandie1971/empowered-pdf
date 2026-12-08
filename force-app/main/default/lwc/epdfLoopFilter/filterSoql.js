/**
 * Turns loop filter conditions picked from dropdowns into SOQL, and reads simple SOQL back into conditions.
 * Pure functions, no Salesforce imports, so they can be unit tested on their own.
 *
 * A condition is { field, op, value, values }:
 *   field   API name on the related object
 *   op      one of the keys in OPS below
 *   value   single value (text, number, or yyyy-mm-dd date)
 *   values  list of picklist values for "is any of" / "is none of" / "includes any of"
 */

const NUMERIC = ['CURRENCY', 'DOUBLE', 'INTEGER', 'PERCENT', 'LONG'];
const TEXT = ['STRING', 'EMAIL', 'PHONE', 'URL', 'TEXTAREA', 'COMBOBOX'];

/** Which group of conditions a Salesforce field type gets, or null if it can't be filtered here. */
export function categoryOf(type) {
    const t = (type || '').toUpperCase();
    if (t === 'BOOLEAN') return 'bool';
    if (t === 'PICKLIST') return 'pick';
    if (t === 'MULTIPICKLIST') return 'multi';
    if (t === 'DATE') return 'date';
    if (t === 'DATETIME') return 'datetime';
    if (NUMERIC.includes(t)) return 'num';
    if (TEXT.includes(t)) return 'text';
    if (t === 'REFERENCE' || t === 'ID') return 'ref';
    return null;
}

/**
 * Conditions per category. input says what the value box is:
 * none, pick (one picklist value), picks (several), date, number, days, text.
 */
const OPS = {
    bool: [
        { op: 'is_true', label: 'is checked', input: 'none' },
        { op: 'is_false', label: 'is not checked', input: 'none' }
    ],
    pick: [
        { op: 'eq', label: 'is', input: 'pick' },
        { op: 'ne', label: 'is not', input: 'pick' },
        { op: 'in', label: 'is any of', input: 'picks' },
        { op: 'notin', label: 'is none of', input: 'picks' },
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' }
    ],
    multi: [
        { op: 'includes', label: 'includes any of', input: 'picks' },
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' }
    ],
    date: [
        { op: 'year_param', label: 'is in the year entered when generating', input: 'none' },
        { op: 'this_year', label: 'is this year', input: 'none' },
        { op: 'last_year', label: 'is last year', input: 'none' },
        { op: 'last_n_days', label: 'is in the last N days', input: 'days' },
        { op: 'on', label: 'is on', input: 'date' },
        { op: 'gte', label: 'is on or after', input: 'date' },
        { op: 'lt', label: 'is before', input: 'date' },
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' }
    ],
    num: [
        { op: 'eq', label: 'equals', input: 'number' },
        { op: 'ne', label: 'does not equal', input: 'number' },
        { op: 'gt', label: 'is greater than', input: 'number' },
        { op: 'gte', label: 'is at least', input: 'number' },
        { op: 'lt', label: 'is less than', input: 'number' },
        { op: 'lte', label: 'is at most', input: 'number' },
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' }
    ],
    text: [
        { op: 'eq', label: 'is', input: 'text' },
        { op: 'ne', label: 'is not', input: 'text' },
        { op: 'contains', label: 'contains', input: 'text' },
        { op: 'starts', label: 'starts with', input: 'text' },
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' }
    ],
    ref: [
        { op: 'blank', label: 'is blank', input: 'none' },
        { op: 'notblank', label: 'is not blank', input: 'none' },
        { op: 'eq', label: 'is (record Id)', input: 'text' }
    ]
};
OPS.datetime = OPS.date.filter((o) => o.op !== 'on');

export function opsFor(category) {
    return OPS[category] || [];
}

export function opInfo(category, op) {
    return opsFor(category).find((o) => o.op === op);
}

const NUM_SYMBOL = { eq: '=', ne: '!=', gt: '>', gte: '>=', lt: '<', lte: '<=' };

function quote(v) {
    return "'" + String(v).replace(/\\/g, '\\\\').replace(/'/g, "\\'") + "'";
}

function likeQuote(v, pattern) {
    const esc = String(v).replace(/\\/g, '\\\\').replace(/'/g, "\\'").replace(/%/g, '\\%').replace(/_/g, '\\_');
    return "'" + pattern.replace('V', esc) + "'";
}

function dateLiteral(value, category) {
    return category === 'datetime' ? value + 'T00:00:00Z' : value;
}

/** True when the condition has everything it needs to become SOQL. */
export function isComplete(cond, category) {
    const info = opInfo(category, cond.op);
    if (!cond.field || !info) return false;
    switch (info.input) {
        case 'none':
            return true;
        case 'picks':
            return Array.isArray(cond.values) && cond.values.length > 0;
        case 'number':
            return cond.value !== '' && cond.value != null && !isNaN(Number(cond.value));
        case 'days':
            return /^\d+$/.test(String(cond.value || ''));
        case 'date':
            return /^\d{4}-\d{2}-\d{2}$/.test(String(cond.value || ''));
        default:
            return cond.value != null && String(cond.value) !== '';
    }
}

/** One condition as a SOQL clause, or null if it isn't complete. */
export function conditionToSoql(cond, category) {
    if (!isComplete(cond, category)) return null;
    const f = cond.field;
    const v = cond.value;
    switch (cond.op) {
        case 'is_true':
            return `${f} = true`;
        case 'is_false':
            return `${f} = false`;
        case 'blank':
            return `${f} = null`;
        case 'notblank':
            return `${f} != null`;
        case 'in':
            return `${f} IN (${cond.values.map(quote).join(', ')})`;
        case 'notin':
            return `${f} NOT IN (${cond.values.map(quote).join(', ')})`;
        case 'includes':
            return `${f} INCLUDES (${cond.values.map(quote).join(', ')})`;
        case 'contains':
            return `${f} LIKE ${likeQuote(v, '%V%')}`;
        case 'starts':
            return `${f} LIKE ${likeQuote(v, 'V%')}`;
        case 'year_param':
            return `CALENDAR_YEAR(${f}) = :year`;
        case 'this_year':
            return `${f} = THIS_YEAR`;
        case 'last_year':
            return `${f} = LAST_YEAR`;
        case 'last_n_days':
            return `${f} = LAST_N_DAYS:${parseInt(v, 10)}`;
        default:
            break;
    }
    if (category === 'date' || category === 'datetime') {
        const sym = { on: '=', gte: '>=', lt: '<' }[cond.op];
        return sym ? `${f} ${sym} ${dateLiteral(v, category)}` : null;
    }
    if (category === 'num') {
        return `${f} ${NUM_SYMBOL[cond.op]} ${Number(v)}`;
    }
    return cond.op === 'ne' ? `${f} != ${quote(v)}` : `${f} = ${quote(v)}`;
}

/** Splits a WHERE clause on top-level AND, ignoring ANDs inside quotes or parentheses. */
export function splitAnd(where) {
    const parts = [];
    let depth = 0;
    let inQuote = false;
    let start = 0;
    const s = where;
    for (let i = 0; i < s.length; i++) {
        const ch = s[i];
        if (inQuote) {
            if (ch === '\\') i++;
            else if (ch === "'") inQuote = false;
            continue;
        }
        if (ch === "'") inQuote = true;
        else if (ch === '(') depth++;
        else if (ch === ')') depth--;
        else if (depth === 0 && /\s/.test(ch)) {
            const m = /^\s+AND\s+/i.exec(s.slice(i));
            if (m) {
                parts.push(s.slice(start, i).trim());
                i += m[0].length - 1;
                start = i + 1;
            }
        }
    }
    parts.push(s.slice(start).trim());
    return parts.filter((p) => p.length);
}

function unquote(lit) {
    const m = /^'((?:[^'\\]|\\.)*)'$/.exec(lit.trim());
    return m ? m[1].replace(/\\(.)/g, '$1') : null;
}

function parseList(inner) {
    const out = [];
    const re = /\s*('(?:[^'\\]|\\.)*')\s*(,|$)/gy;
    let m;
    let used = 0;
    while (used < inner.length && (m = re.exec(inner)) !== null) {
        out.push(unquote(m[1]));
        used = re.lastIndex;
        if (!m[2]) break;
    }
    return used === inner.length && out.length ? out : null;
}

/**
 * Reads one SOQL clause back into a condition. fieldsByName maps lowercase API name to { apiName, type }.
 * Returns null when the clause isn't one the dropdowns can show.
 */
export function parseClause(clause, fieldsByName) {
    const c = clause.trim().replace(/^\((.*)\)$/s, '$1').trim();
    const field = (name) => fieldsByName[(name || '').toLowerCase()];
    const make = (f, op, extra) => {
        const category = categoryOf(f.type);
        const cond = { field: f.apiName, op, value: '', values: [], ...extra };
        return opInfo(category, op) && isComplete(cond, category) ? cond : null;
    };
    let m;

    if ((m = /^CALENDAR_YEAR\(\s*(\w+)\s*\)\s*=\s*:year$/i.exec(c))) {
        const f = field(m[1]);
        return f ? make(f, 'year_param') : null;
    }
    if ((m = /^(\w+)\s*=\s*(true|false)$/i.exec(c))) {
        const f = field(m[1]);
        return f ? make(f, m[2].toLowerCase() === 'true' ? 'is_true' : 'is_false') : null;
    }
    if ((m = /^(\w+)\s*(=|!=)\s*null$/i.exec(c))) {
        const f = field(m[1]);
        return f ? make(f, m[2] === '=' ? 'blank' : 'notblank') : null;
    }
    if ((m = /^(\w+)\s*=\s*(THIS_YEAR|LAST_YEAR)$/i.exec(c))) {
        const f = field(m[1]);
        return f ? make(f, m[2].toUpperCase() === 'THIS_YEAR' ? 'this_year' : 'last_year') : null;
    }
    if ((m = /^(\w+)\s*=\s*LAST_N_DAYS:(\d+)$/i.exec(c))) {
        const f = field(m[1]);
        return f ? make(f, 'last_n_days', { value: m[2] }) : null;
    }
    if ((m = /^(\w+)\s+(NOT\s+IN|IN|INCLUDES)\s*\((.*)\)$/is.exec(c))) {
        const f = field(m[1]);
        const values = parseList(m[3]);
        if (!f || !values) return null;
        const kw = m[2].toUpperCase().replace(/\s+/g, ' ');
        return make(f, kw === 'IN' ? 'in' : kw === 'NOT IN' ? 'notin' : 'includes', { values });
    }
    if ((m = /^(\w+)\s+LIKE\s+'((?:[^'\\]|\\.)*)'$/i.exec(c))) {
        const f = field(m[1]);
        if (!f) return null;
        const raw = m[2];
        const endsWithWildcard = raw.endsWith('%') && !raw.endsWith('\\%');
        if (!endsWithWildcard || raw.length < 2) return null;
        const op = raw.startsWith('%') ? 'contains' : 'starts';
        const inner = op === 'contains' ? raw.slice(1, -1) : raw.slice(0, -1);
        if (!inner || /(^|[^\\])[%_]/.test(inner)) return null;
        return make(f, op, { value: inner.replace(/\\(.)/g, '$1') });
    }
    if ((m = /^(\w+)\s*(!=|>=|<=|=|>|<)\s*(.+)$/s.exec(c))) {
        const f = field(m[1]);
        if (!f) return null;
        const category = categoryOf(f.type);
        const sym = m[2];
        const lit = m[3].trim();
        if (category === 'num' && /^-?\d+(\.\d+)?$/.test(lit)) {
            const op = Object.keys(NUM_SYMBOL).find((k) => NUM_SYMBOL[k] === sym);
            return make(f, op, { value: lit });
        }
        if (category === 'date' || category === 'datetime') {
            const dm = category === 'date' ? /^(\d{4}-\d{2}-\d{2})$/.exec(lit) : /^(\d{4}-\d{2}-\d{2})T00:00:00Z$/i.exec(lit);
            const op = { '=': 'on', '>=': 'gte', '<': 'lt' }[sym];
            return dm && op ? make(f, op, { value: dm[1] }) : null;
        }
        const text = unquote(lit);
        if (text === null || (sym !== '=' && sym !== '!=')) return null;
        if (category === 'pick') return make(f, sym === '=' ? 'eq' : 'ne', { value: text });
        if (category === 'text') return make(f, sym === '=' ? 'eq' : 'ne', { value: text });
        if (category === 'ref' && sym === '=') return make(f, 'eq', { value: text });
        return null;
    }
    return null;
}

/** Reads "Field ASC" / "Field DESC" back; null if it's more than one simple field. */
export function parseOrderBy(orderBy, fieldsByName) {
    const m = /^\s*(\w+)(?:\s+(ASC|DESC))?\s*$/i.exec(orderBy || '');
    if (!m) return null;
    const f = fieldsByName[m[1].toLowerCase()];
    return f ? { field: f.apiName, dir: (m[2] || 'ASC').toUpperCase() } : null;
}

/** Finds related lists the template loops over: {{#each X}}, {{sum X.Field}}, {{count X}}. */
export function detectRelationships(body) {
    const text = (body || '').replace(/<[^>]*>/g, '').replace(/&nbsp;/g, ' ');
    const found = [];
    const re = /\{\{\s*(?:#each\s+([A-Za-z0-9_]+)|sum\s+([A-Za-z0-9_]+)\.|count\s+([A-Za-z0-9_]+))/gi;
    let m;
    while ((m = re.exec(text)) !== null) {
        const name = m[1] || m[2] || m[3];
        if (!found.some((n) => n.toLowerCase() === name.toLowerCase())) {
            found.push(name);
        }
    }
    return found;
}
