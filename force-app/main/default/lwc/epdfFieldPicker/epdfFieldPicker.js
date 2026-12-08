import { LightningElement, api } from 'lwc';
import getFieldTree from '@salesforce/apex/EPDF_Controller.getFieldTree';

const FORMAT_HINTS = {
    CURRENCY: ' | currency',
    DATE: ' | date',
    DATETIME: ' | date:MMMM d, yyyy h:mm a',
    PERCENT: ' | number:2'
};

export default class EpdfFieldPicker extends LightningElement {
    _objectApiName;
    stack = [];
    tree;
    search = '';
    copiedMessage = '';
    manualTag = '';
    errorMessage = '';
    loading = false;

    @api
    get objectApiName() {
        return this._objectApiName;
    }
    set objectApiName(value) {
        if (value !== this._objectApiName) {
            this._objectApiName = value;
            this.reset();
        }
    }

    reset() {
        this.search = '';
        this.copiedMessage = '';
        if (!this._objectApiName) {
            this.stack = [];
            this.tree = undefined;
            return;
        }
        this.stack = [{ objectApiName: this._objectApiName, label: this._objectApiName, prefix: '', loopRel: null }];
        this.load();
    }

    get current() {
        return this.stack[this.stack.length - 1];
    }

    async load() {
        this.loading = true;
        this.errorMessage = '';
        try {
            this.tree = await getFieldTree({ objectApiName: this.current.objectApiName });
            if (this.stack.length === 1) {
                this.stack = [{ ...this.stack[0], label: this.tree.objectLabel }];
            }
        } catch (e) {
            this.errorMessage = e?.body?.message || e?.message || 'Could not load fields.';
        } finally {
            this.loading = false;
        }
    }

    get breadcrumbs() {
        return this.stack.map((s, i) => ({ key: String(i), index: i, label: s.label }));
    }

    get isRoot() {
        return this.stack.length === 1;
    }

    get inLoop() {
        return !!this.current?.loopRel;
    }

    get loopRel() {
        return this.current?.loopRel;
    }

    get fieldRows() {
        if (!this.tree) {
            return [];
        }
        const term = this.search.trim().toLowerCase();
        return this.tree.fields
            .filter((f) => !term || f.label.toLowerCase().includes(term) || f.apiName.toLowerCase().includes(term))
            .map((f) => ({
                key: f.apiName,
                label: f.label,
                apiName: f.apiName,
                type: f.type,
                tag: `{{${this.current.prefix}${f.apiName}${FORMAT_HINTS[f.type] || ''}}}`,
                canDrill: !!f.relationshipName && this.stack.length < 6
            }));
    }

    get childRows() {
        if (!this.tree || !this.isRoot) {
            return [];
        }
        const term = this.search.trim().toLowerCase();
        return this.tree.children
            .filter((c) => !term || c.relationshipName.toLowerCase().includes(term) || c.label.toLowerCase().includes(term))
            .map((c) => ({ key: c.relationshipName, ...c }));
    }

    get hasChildren() {
        return this.childRows.length > 0;
    }

    get loopSnippets() {
        if (!this.inLoop || this.stack.length < 2 || !this.tree) {
            return [];
        }
        const rel = this.loopRel;
        const snippets = [
            { key: 'block', label: 'Loop block (put a table row or paragraphs between)', tag: `{{#each ${rel}}} … {{/each}}` },
            { key: 'start', label: 'Loop start', tag: `{{#each ${rel}}}` },
            { key: 'end', label: 'Loop end', tag: '{{/each}}' },
            { key: 'count', label: 'Row count (outside the loop)', tag: `{{count ${rel}}}` },
            { key: 'index', label: 'Row number (inside the loop)', tag: '{{$index}}' }
        ];
        if (this.current.prefix === '') {
            this.tree.fields
                .filter((f) => f.type === 'CURRENCY' || f.type === 'DOUBLE')
                .forEach((f) =>
                    snippets.push({
                        key: `sum-${f.apiName}`,
                        label: `Total of ${f.label} (outside the loop)`,
                        tag: `{{sum ${rel}.${f.apiName}${f.type === 'CURRENCY' ? ' | currency' : ''}}}`
                    })
                );
        }
        return snippets;
    }

    get hasSnippets() {
        return this.loopSnippets.length > 0;
    }

    get specialTags() {
        return [
            { key: 'today', label: "Today's date", tag: '{{$today | date}}' },
            { key: 'param', label: 'Parameter (e.g. tax year)', tag: '{{$param.year}}' },
            { key: 'if', label: 'Show only if a field has a value', tag: '{{#if FieldName}} … {{else}} … {{/if}}' }
        ];
    }

    handleSearch(event) {
        this.search = event.target.value || '';
    }

    handleDrill(event) {
        const apiName = event.currentTarget.dataset.api;
        const f = this.tree.fields.find((x) => x.apiName === apiName);
        if (!f) {
            return;
        }
        this.stack = [
            ...this.stack,
            {
                objectApiName: f.referenceTo,
                label: f.relationshipName,
                prefix: `${this.current.prefix}${f.relationshipName}.`,
                loopRel: this.current.loopRel
            }
        ];
        this.search = '';
        this.load();
    }

    handleLoop(event) {
        const rel = event.currentTarget.dataset.rel;
        const c = this.tree.children.find((x) => x.relationshipName === rel);
        if (!c) {
            return;
        }
        this.stack = [...this.stack, { objectApiName: c.childObject, label: `${rel} (loop)`, prefix: '', loopRel: rel }];
        this.search = '';
        this.load();
    }

    handleCrumb(event) {
        const index = Number(event.currentTarget.dataset.index);
        if (index === this.stack.length - 1) {
            return;
        }
        this.stack = this.stack.slice(0, index + 1);
        this.search = '';
        this.load();
    }

    async handleCopy(event) {
        const tag = event.currentTarget.dataset.tag;
        const tagEl = event.currentTarget.classList.contains('tag') ? event.currentTarget : null;
        this.manualTag = '';
        // The textarea route runs synchronously inside the click, which Lightning allows most reliably.
        if (this.copyWithTextarea(tag) || (await this.copyWithClipboardApi(tag))) {
            this.copiedMessage = `Copied ${tag} — paste it into your Word document.`;
            this.selectText(tagEl);
            return;
        }
        // Both copy routes are blocked: show the tag in a selected box so Cmd/Ctrl+C works.
        this.copiedMessage = '';
        this.manualTag = tag;
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        setTimeout(() => {
            const box = this.template.querySelector('[data-id="manual-tag"]');
            if (box) {
                box.focus();
                box.select();
            }
        }, 0);
    }

    /** Highlights the clicked tag so it is visibly selected (and Cmd/Ctrl+C also works). */
    selectText(el) {
        try {
            if (el && window.getSelection) {
                const range = document.createRange();
                range.selectNodeContents(el);
                const sel = window.getSelection();
                sel.removeAllRanges();
                sel.addRange(range);
            }
        } catch (e) {
            // Selection is a nicety; ignore if Lightning blocks it.
        }
    }

    async copyWithClipboardApi(text) {
        try {
            if (navigator.clipboard && navigator.clipboard.writeText) {
                await navigator.clipboard.writeText(text);
                return true;
            }
        } catch (e) {
            // Blocked by the browser or Lightning security; fall through.
        }
        return false;
    }

    copyWithTextarea(text) {
        const ta = this.template.querySelector('[data-id="clip"]');
        if (!ta) {
            return false;
        }
        let ok = false;
        try {
            ta.value = text;
            ta.focus();
            ta.select();
            ta.setSelectionRange(0, text.length);
            ok = document.execCommand('copy');
        } catch (e) {
            ok = false;
        }
        ta.blur();
        return ok;
    }

    handleManualFocus(event) {
        event.target.select();
    }
}
