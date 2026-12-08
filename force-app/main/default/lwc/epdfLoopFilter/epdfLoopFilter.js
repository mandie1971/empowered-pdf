import { LightningElement, api } from 'lwc';
import getFieldTree from '@salesforce/apex/EPDF_Controller.getFieldTree';
import getPicklistValues from '@salesforce/apex/EPDF_Controller.getPicklistValues';
import {
    categoryOf,
    opsFor,
    opInfo,
    isComplete,
    conditionToSoql,
    splitAnd,
    parseClause,
    parseOrderBy,
    detectRelationships
} from './filterSoql';

const KNOWN_KEYS = ['where', 'orderby', 'limit'];
let keySeq = 0;
const nextKey = () => `k${++keySeq}`;

/**
 * Builds the Loop Config JSON from dropdowns: one card per related list, with
 * Field / condition / value rows, a sort order and a row limit.
 * Fires "filterchange" with detail { value } whenever the JSON changes.
 */
export default class EpdfLoopFilter extends LightningElement {
    _rootObject = '';
    _body = '';
    _value = '';
    _lastEmitted = null;
    _initSeq = 0;

    loading = false;
    loadError = '';
    children = [];
    fieldsByObject = {};
    picklists = {};
    cards = [];
    advanced = false;
    advancedText = '';
    advancedReason = '';
    addChoice = null;
    showAddAnother = false;

    /** "loops" (default): filters a template's related lists. "records": one filter on the root object itself (Batch Letters). */
    @api mode = 'loops';

    get isRecords() {
        return this.mode === 'records';
    }

    get isLoops() {
        return !this.isRecords;
    }

    @api
    get rootObject() {
        return this._rootObject;
    }
    set rootObject(v) {
        const next = v || '';
        if (next !== this._rootObject) {
            this._rootObject = next;
            this.init();
        }
    }

    @api
    get body() {
        return this._body;
    }
    set body(v) {
        const next = v || '';
        if (next !== this._body) {
            this._body = next;
            this.addDetectedCards();
        }
    }

    @api
    get value() {
        return this._value;
    }
    set value(v) {
        const next = v || '';
        if (next === this._value) {
            return;
        }
        this._value = next;
        if (next !== this._lastEmitted) {
            this.init();
        }
    }

    connectedCallback() {
        this.init();
    }

    // ------------------------------------------------------------ loading

    async init() {
        const seq = ++this._initSeq;
        this.cards = [];
        this.loadError = '';
        if (!this._rootObject) {
            return;
        }
        this.loading = true;
        try {
            if (this.isRecords) {
                this.children = [{ relationshipName: this._rootObject, childObject: this._rootObject, label: this._rootObject }];
            } else {
                const tree = await getFieldTree({ objectApiName: this._rootObject });
                if (seq !== this._initSeq) return;
                this.children = tree.children || [];
            }
            await this.loadFromValue(seq);
        } catch (e) {
            if (seq === this._initSeq) {
                this.loadError = (e && e.body && e.body.message) || 'Could not load related lists.';
            }
        } finally {
            if (seq === this._initSeq) {
                this.loading = false;
            }
        }
    }

    async loadFromValue(seq) {
        const raw = (this._value || '').trim();
        let config = {};
        if (raw) {
            try {
                config = JSON.parse(raw);
            } catch (e) {
                this.goAdvanced(raw, 'The saved filter is not valid JSON, so it is shown as text.');
                return;
            }
            if (!config || typeof config !== 'object' || Array.isArray(config)) {
                this.goAdvanced(raw, 'The saved filter is not in the expected format, so it is shown as text.');
                return;
            }
        }

        const cards = [];
        for (const rel of Object.keys(config)) {
            const child = this.childFor(rel);
            const entry = config[rel];
            if (!child || !entry || typeof entry !== 'object') {
                this.goAdvanced(raw, this.isRecords
                    ? `The saved filter is for ${rel}, not ${this._rootObject}, so it is shown as text.`
                    : `"${rel}" isn't a related list on ${this._rootObject}, so the filter is shown as text.`);
                return;
            }
            // eslint-disable-next-line no-await-in-loop
            await this.loadFields(child.childObject);
            if (seq !== this._initSeq) return;
            const card = this.cardFromEntry(child, entry);
            if (!card) {
                this.goAdvanced(raw, `The ${child.relationshipName} filter uses something the dropdowns can't show, so it is shown as text.`);
                return;
            }
            cards.push(card);
        }
        this.advanced = false;
        this.advancedText = '';
        this.advancedReason = '';
        this.cards = cards;
        await this.addDetectedCards();
    }

    cardFromEntry(child, entry) {
        const lowered = {};
        Object.keys(entry).forEach((k) => {
            lowered[k.toLowerCase()] = entry[k];
        });
        if (Object.keys(lowered).some((k) => !KNOWN_KEYS.includes(k))) {
            return null;
        }
        const fields = this.fieldMap(child.childObject);
        const conditions = [];
        const where = (lowered.where || '').trim();
        if (where) {
            for (const clause of splitAnd(where)) {
                const cond = parseClause(clause, fields);
                if (!cond) return null;
                conditions.push({ key: nextKey(), ...cond });
                this.loadPicklist(child.childObject, cond.field);
            }
        }
        let sortField = '';
        let sortDir = 'ASC';
        if (lowered.orderby) {
            const ob = parseOrderBy(String(lowered.orderby), fields);
            if (!ob) return null;
            sortField = ob.field;
            sortDir = ob.dir;
        }
        let limit = '';
        if (lowered.limit !== undefined && lowered.limit !== null && lowered.limit !== '') {
            if (!/^\d+$/.test(String(lowered.limit))) return null;
            limit = String(lowered.limit);
        }
        const extra = { sortField, sortDir, limit };
        if (conditions.length) extra.conditions = conditions;
        return this.newCard(child, extra);
    }

    newCard(child, extra) {
        return {
            key: nextKey(),
            rel: child.relationshipName,
            childObject: child.childObject,
            conditions: [{ key: nextKey(), field: '', op: '', value: '', values: [] }],
            sortField: '',
            sortDir: 'ASC',
            limit: '',
            ...extra
        };
    }

    /** Adds an empty card for each related list the template uses that doesn't have one yet. */
    async addDetectedCards() {
        if (this.advanced || !this.children.length) {
            return;
        }
        const seq = this._initSeq;
        if (this.isRecords) {
            if (!this.cards.length) {
                const root = this.children[0];
                await this.loadFields(root.childObject);
                if (seq !== this._initSeq) return;
                this.cards = [this.newCard(root, {})];
            }
            return;
        }
        const added = [];
        for (const name of detectRelationships(this._body)) {
            const child = this.childFor(name);
            if (!child || this.cards.some((c) => c.rel.toLowerCase() === child.relationshipName.toLowerCase())) {
                continue;
            }
            // eslint-disable-next-line no-await-in-loop
            await this.loadFields(child.childObject);
            if (seq !== this._initSeq) return;
            added.push(this.newCard(child, {}));
        }
        if (added.length) {
            this.cards = [...this.cards, ...added];
        }
    }

    async loadFields(objectName) {
        if (this.fieldsByObject[objectName]) {
            return;
        }
        const tree = await getFieldTree({ objectApiName: objectName });
        const fields = (tree.fields || []).filter((f) => f.filterable !== false && categoryOf(f.type));
        this.fieldsByObject = { ...this.fieldsByObject, [objectName]: fields };
    }

    async loadPicklist(objectName, fieldName) {
        const f = this.fieldInfo(objectName, fieldName);
        const cat = f && categoryOf(f.type);
        const key = `${objectName}.${fieldName}`;
        if ((cat !== 'pick' && cat !== 'multi') || this.picklists[key]) {
            return;
        }
        this.picklists = { ...this.picklists, [key]: [] };
        try {
            const opts = await getPicklistValues({ objectApiName: objectName, fieldApiName: fieldName });
            this.picklists = { ...this.picklists, [key]: opts };
        } catch (e) {
            this.picklists = { ...this.picklists, [key]: [] };
        }
    }

    childFor(name) {
        const lower = (name || '').toLowerCase();
        return this.children.find((c) => c.relationshipName.toLowerCase() === lower);
    }

    fieldMap(objectName) {
        const map = {};
        (this.fieldsByObject[objectName] || []).forEach((f) => {
            map[f.apiName.toLowerCase()] = f;
        });
        return map;
    }

    fieldInfo(objectName, fieldName) {
        return (this.fieldsByObject[objectName] || []).find((f) => f.apiName === fieldName);
    }

    // ------------------------------------------------------------ output

    buildConfig() {
        const out = {};
        this.cards.forEach((card) => {
            const entry = {};
            const clauses = card.conditions
                .map((c) => {
                    const f = this.fieldInfo(card.childObject, c.field);
                    return f ? conditionToSoql(c, categoryOf(f.type)) : null;
                })
                .filter((s) => s);
            if (clauses.length) entry.where = clauses.join(' AND ');
            if (card.sortField) entry.orderBy = `${card.sortField} ${card.sortDir}`;
            if (/^\d+$/.test(card.limit) && Number(card.limit) > 0) entry.limit = Number(card.limit);
            if (Object.keys(entry).length) out[card.rel] = entry;
        });
        return Object.keys(out).length ? JSON.stringify(out, null, 2) : '';
    }

    emit(value) {
        this._lastEmitted = value;
        this._value = value;
        this.dispatchEvent(new CustomEvent('filterchange', { detail: { value } }));
    }

    commit(cards) {
        this.cards = cards;
        this.emit(this.buildConfig());
    }

    goAdvanced(text, reason) {
        this.advanced = true;
        this.advancedText = text;
        this.advancedReason = reason || '';
        this.cards = [];
    }

    // ------------------------------------------------------------ view

    get hasRoot() {
        return !!this._rootObject;
    }

    get showCards() {
        return this.hasRoot && !this.advanced && !this.loading && !this.loadError;
    }

    get showNoCardsHint() {
        return this.isLoops && this.noCards;
    }

    get noCards() {
        return this.cards.length === 0;
    }

    get firstRel() {
        return this.cards.length ? this.cards[0].rel : '';
    }

    handleShowAddAnother() {
        this.showAddAnother = true;
    }

    handleHideAddAnother() {
        this.showAddAnother = false;
    }

    get limitLabel() {
        return this.isRecords ? 'At most (records)' : 'Show at most (rows)';
    }

    get advancedLabel() {
        return this.isRecords ? 'Filter (JSON)' : 'Loop Config (JSON)';
    }

    get advancedHelp() {
        return this.isRecords
            ? 'Keyed by object name, with optional where (a SOQL condition), orderBy, and limit.'
            : 'Keyed by related list name, each with optional where (a SOQL condition), orderBy, and limit. :year is filled in when generating.';
    }

    get usesYearParam() {
        return this.cards.some((c) => c.conditions.some((x) => x.op === 'year_param'));
    }

    get addOptions() {
        const used = new Set(this.cards.map((c) => c.rel.toLowerCase()));
        return this.children
            .filter((c) => !used.has(c.relationshipName.toLowerCase()))
            .map((c) => ({ label: `${c.relationshipName} (${c.label})`, value: c.relationshipName }));
    }

    get viewCards() {
        const detected = detectRelationships(this._body).map((n) => n.toLowerCase());
        return this.cards.map((card) => {
            const fields = this.fieldsByObject[card.childObject] || [];
            const fieldOptions = fields.map((f) => ({ label: `${f.label} (${f.apiName})`, value: f.apiName }));
            const sortInfo = fields.find((f) => f.apiName === card.sortField);
            const sortCat = sortInfo && categoryOf(sortInfo.type);
            const dirLabels =
                sortCat === 'date' || sortCat === 'datetime'
                    ? ['Oldest first', 'Newest first']
                    : sortCat === 'num'
                      ? ['Smallest first', 'Largest first']
                      : ['A to Z', 'Z to A'];
            const conditions = card.conditions.map((c) => this.viewCondition(card, c, fields));
            const isUsed = detected.includes(card.rel.toLowerCase());
            return {
                key: card.key,
                rel: card.rel,
                childObject: card.childObject,
                isUsed,
                unusedWarning: this.isLoops && !isUsed && this._body
                    ? `This template doesn't use ${card.rel} yet, so this filter has no effect until it does.`
                    : '',
                hasConditions: conditions.length > 0,
                conditions,
                fieldOptions,
                sortOptions: [{ label: 'No particular order', value: '' }, ...fieldOptions],
                sortField: card.sortField,
                hasSort: !!card.sortField,
                sortDir: card.sortDir,
                dirOptions: [
                    { label: dirLabels[0], value: 'ASC' },
                    { label: dirLabels[1], value: 'DESC' }
                ],
                limit: card.limit,
                summary: this.summary(card, conditions, dirLabels)
            };
        });
    }

    viewCondition(card, c, fields) {
        const f = fields.find((x) => x.apiName === c.field);
        const cat = f ? categoryOf(f.type) : null;
        const info = cat ? opInfo(cat, c.op) : null;
        const input = info ? info.input : 'none';
        const picks = this.picklists[`${card.childObject}.${c.field}`] || [];
        const complete = cat ? isComplete(c, cat) : false;
        return {
            key: c.key,
            field: c.field,
            op: c.op,
            value: c.value,
            values: c.values,
            opOptions: (cat ? opsFor(cat) : [])
                .filter((o) => this.isLoops || !/param/.test(o.op))
                .map((o) => ({ label: o.label, value: o.op })),
            hasField: !!f,
            showPick: input === 'pick',
            showPicks: input === 'picks',
            showDate: input === 'date',
            showNumber: input === 'number',
            showDays: input === 'days',
            showText: input === 'text',
            picklistOptions: picks.map((p) => ({ label: p.label, value: p.value })),
            incomplete: !!f && !complete,
            phrase: f && info && complete ? this.phrase(f, info, c, picks) : ''
        };
    }

    phrase(f, info, c, picks) {
        const label = (v) => {
            const p = picks.find((x) => x.value === v);
            return p ? p.label : v;
        };
        let value = '';
        switch (info.input) {
            case 'picks':
                value = c.values.map(label).join(', ');
                break;
            case 'pick':
                value = label(c.value);
                break;
            case 'days':
                return `${f.label} is in the last ${c.value} days`;
            case 'text':
                value = `"${c.value}"`;
                break;
            case 'none':
                break;
            default:
                value = c.value;
        }
        return `${f.label} ${info.label}${value ? ' ' + value : ''}`;
    }

    summary(card, conditions, dirLabels) {
        const phrases = conditions.filter((c) => c.phrase).map((c) => c.phrase);
        const what = this.isRecords ? `${card.rel} records` : card.rel;
        let s = phrases.length ? `Includes ${what} where ${phrases.join(' and ')}` : `Includes all ${what}`;
        if (card.sortField) {
            const f = this.fieldInfo(card.childObject, card.sortField);
            s += `, sorted by ${f ? f.label : card.sortField} (${(card.sortDir === 'DESC' ? dirLabels[1] : dirLabels[0]).toLowerCase()})`;
        }
        if (/^\d+$/.test(card.limit) && Number(card.limit) > 0) {
            s += `, at most ${card.limit}`;
        }
        return s + '.';
    }

    // ------------------------------------------------------------ handlers

    updateCard(cardKey, fn) {
        this.commit(this.cards.map((c) => (c.key === cardKey ? fn({ ...c }) : c)));
    }

    updateCondition(cardKey, condKey, fn) {
        this.updateCard(cardKey, (card) => {
            card.conditions = card.conditions.map((x) => (x.key === condKey ? fn({ ...x }) : x));
            return card;
        });
    }

    handleAddChoice(event) {
        const child = this.childFor(event.detail.value);
        // Reset the dropdown so it's ready to add another.
        this.addChoice = event.detail.value;
        Promise.resolve().then(() => {
            this.addChoice = null;
        });
        if (!child) return;
        this.showAddAnother = false;
        this.loadFields(child.childObject)
            .then(() => {
                this.commit([...this.cards, this.newCard(child, {})]);
            })
            .catch(() => {
                this.loadError = `Could not load the fields for ${child.relationshipName}.`;
            });
    }

    handleRemoveCard(event) {
        const key = event.currentTarget.dataset.card;
        this.commit(this.cards.filter((c) => c.key !== key));
    }

    handleAddCondition(event) {
        const key = event.currentTarget.dataset.card;
        this.updateCard(key, (card) => {
            card.conditions = [...card.conditions, { key: nextKey(), field: '', op: '', value: '', values: [] }];
            return card;
        });
    }

    handleRemoveCondition(event) {
        const { card, cond } = event.currentTarget.dataset;
        this.updateCard(card, (c) => {
            c.conditions = c.conditions.filter((x) => x.key !== cond);
            return c;
        });
    }

    handleField(event) {
        const { card, cond } = event.target.dataset;
        const fieldName = event.detail.value;
        const cardObj = this.cards.find((c) => c.key === card);
        const f = this.fieldInfo(cardObj.childObject, fieldName);
        const ops = f ? opsFor(categoryOf(f.type)) : [];
        this.loadPicklist(cardObj.childObject, fieldName);
        this.updateCondition(card, cond, (x) => ({ ...x, field: fieldName, op: ops.length ? ops[0].op : '', value: '', values: [] }));
    }

    handleOp(event) {
        const { card, cond } = event.target.dataset;
        const op = event.detail.value;
        this.updateCondition(card, cond, (x) => {
            const keepValue = x.op && this.sameInput(card, x, op);
            return { ...x, op, value: keepValue ? x.value : '', values: keepValue ? x.values : [] };
        });
    }

    sameInput(cardKey, cond, newOp) {
        const card = this.cards.find((c) => c.key === cardKey);
        const f = this.fieldInfo(card.childObject, cond.field);
        const cat = f && categoryOf(f.type);
        const a = cat && opInfo(cat, cond.op);
        const b = cat && opInfo(cat, newOp);
        return !!(a && b && a.input === b.input);
    }

    handleValue(event) {
        const { card, cond } = event.target.dataset;
        const value = event.detail.value;
        this.updateCondition(card, cond, (x) => ({ ...x, value: value == null ? '' : String(value) }));
    }

    handleValues(event) {
        const { card, cond } = event.target.dataset;
        this.updateCondition(card, cond, (x) => ({ ...x, values: [...event.detail.value] }));
    }

    handleSortField(event) {
        const key = event.target.dataset.card;
        this.updateCard(key, (c) => ({ ...c, sortField: event.detail.value || '' }));
    }

    handleSortDir(event) {
        const key = event.target.dataset.card;
        this.updateCard(key, (c) => ({ ...c, sortDir: event.detail.value }));
    }

    handleLimit(event) {
        const key = event.target.dataset.card;
        this.updateCard(key, (c) => ({ ...c, limit: (event.detail.value || '').trim() }));
    }

    handleShowAdvanced() {
        this.advancedText = this.buildConfig();
        this.advancedReason = '';
        this.advanced = true;
    }

    handleAdvancedText(event) {
        this.advancedText = event.detail.value;
        this.emit(this.advancedText);
    }

    async handleShowDropdowns() {
        this._value = this.advancedText;
        this.advancedReason = '';
        await this.loadFromValue(this._initSeq);
    }
}
