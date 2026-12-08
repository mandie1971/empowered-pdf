import { LightningElement } from 'lwc';
import LightningConfirm from 'lightning/confirm';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import canManage from '@salesforce/apex/EPDF_BatchController.canManage';
import getSelections from '@salesforce/apex/EPDF_BatchController.getSelections';
import saveSelection from '@salesforce/apex/EPDF_BatchController.saveSelection';
import deleteSelection from '@salesforce/apex/EPDF_BatchController.deleteSelection';
import getSummary from '@salesforce/apex/EPDF_BatchController.getSummary';
import startBatch from '@salesforce/apex/EPDF_BatchController.startBatch';
import renderBatch from '@salesforce/apex/EPDF_BatchController.renderBatch';
import reprintBatch from '@salesforce/apex/EPDF_BatchController.reprintBatch';
import markSent from '@salesforce/apex/EPDF_BatchController.markSent';
import getObjectOptions from '@salesforce/apex/EPDF_Controller.getObjectOptions';
import getFieldTree from '@salesforce/apex/EPDF_Controller.getFieldTree';
import getTemplatesForObject from '@salesforce/apex/EPDF_Controller.getTemplatesForObject';
import previewHtml from '@salesforce/apex/EPDF_Controller.previewHtml';
import { setSafeHtml } from 'c/epdfSafeHtml';

const LETTERS = 'letters';
const LABELS = 'labels';
const CLEARABLE = ['STRING', 'PICKLIST', 'MULTIPICKLIST', 'BOOLEAN', 'TEXTAREA', 'DATE', 'DATETIME', 'DOUBLE', 'INTEGER', 'CURRENCY', 'PERCENT', 'EMAIL', 'PHONE', 'URL', 'REFERENCE'];

// Mirrors the PDF base CSS (EPDF_MergeService.buildCss).
const PREVIEW_CSS =
    '<style>' +
    '.epdf-doc { font-family: Arial, Helvetica, sans-serif; font-size: 11pt; line-height: 1.35; color: #222222; }' +
    '.epdf-doc p { margin: 0 0 8px 0; }' +
    '.epdf-doc strong, .epdf-doc b { font-weight: bold; }' +
    '.epdf-doc em, .epdf-doc i { font-style: italic; }' +
    '.epdf-doc table { border-collapse: collapse; }' +
    '.epdf-doc td, .epdf-doc th { vertical-align: top; text-align: left; }' +
    '.epdf-doc img { max-width: 100%; }' +
    // Word footers are stored before the body (the PDF engine needs that); move them to the bottom here.
    '.epdf-doc { display: flex; flex-direction: column; }' +
    '.epdf-doc > .epdf-footer { order: 1; margin-top: 24px; padding-top: 8px; border-top: 1px dashed #cccccc; font-size: 9pt; }' +
    '.epdf-doc > .epdf-header { margin-bottom: 12px; }' +
    '</style>';

function errorText(e) {
    return e?.body?.message || e?.message || String(e);
}

function closeTab(win) {
    if (!win) return;
    try {
        win.close();
    } catch (ignore) {
        // the tab may already be gone
    }
}

function emptyDraft() {
    return { id: null, name: '', objectApiName: 'Contact', filter: '', letterTemplateId: null, labelTemplateId: null, clearField: '', dateField: '', saveTo: '' };
}

/**
 * Batch Letters tab: pick a batch selection, generate one PDF of letters (and one of labels) for every
 * record it picks, print them from the browser, then mark the batch as sent.
 */
export default class EpdfBatch extends LightningElement {
    loading = true;
    busy = false;
    errorMessage = '';
    isAdmin = false;
    selections = [];
    selectedId = null;
    summary = null;
    summaryError = '';
    previewOpen = false;
    _previewHtml = '';
    _renderedPreview;
    popupUrl = '';
    popupLabel = '';

    // editing
    editing = false;
    draft = emptyDraft();
    objectOptions = [];
    templateOptions = [];
    fieldOptions = [];
    dateFieldOptions = [];
    lookupFieldOptions = [];

    connectedCallback() {
        this.load();
    }

    renderedCallback() {
        const box = this.template.querySelector('.preview-box');
        if (box && this._renderedPreview !== this._previewHtml) {
            this._renderedPreview = this._previewHtml;
            setSafeHtml(box, PREVIEW_CSS + '<div class="epdf-doc">' + this._previewHtml + '</div>');
        }
    }

    async load(selectId) {
        this.loading = true;
        this.errorMessage = '';
        try {
            const [admin, rows] = await Promise.all([canManage(), getSelections()]);
            this.isAdmin = admin;
            this.selections = rows;
            const keep = selectId || this.selectedId;
            const next = rows.find((r) => r.id === keep) || rows[0];
            if (next) {
                await this.select(next.id);
            } else {
                this.selectedId = null;
                this.summary = null;
            }
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.loading = false;
        }
    }

    async select(id) {
        this.selectedId = id;
        this.summary = null;
        this.summaryError = '';
        this.previewOpen = false;
        this.popupUrl = '';
        try {
            this.summary = await getSummary({ selectionId: id });
        } catch (e) {
            this.summaryError = errorText(e);
        }
    }

    // ------------------------------------------------------------ view

    get hasSelections() {
        return this.selections.length > 0;
    }

    get selectionItems() {
        return this.selections.map((s) => ({
            ...s,
            itemClass: 'slds-nav-vertical__item' + (s.id === this.selectedId ? ' slds-is-active' : ''),
            ariaCurrent: s.id === this.selectedId ? 'page' : null
        }));
    }

    get selected() {
        return this.selections.find((s) => s.id === this.selectedId);
    }

    get hasLetters() {
        return !!(this.selected && this.selected.letterTemplateId);
    }

    get hasLabels() {
        return !!(this.selected && this.selected.labelTemplateId);
    }

    get objectLabel() {
        const s = this.selected;
        return s ? s.objectApiName : '';
    }

    get countText() {
        if (!this.summary) return '';
        const n = this.summary.count;
        const label = (this.selected && this.selected.objectLabel) || this.objectLabel;
        return `${n} ${label} record${n === 1 ? '' : 's'}`;
    }

    get matchVerb() {
        return this.summary && this.summary.count === 1 ? 'matches' : 'match';
    }

    get noRecords() {
        return this.summary && this.summary.count === 0;
    }

    get latestBatch() {
        return (this.summary && this.summary.recent && this.summary.recent[0]) || null;
    }

    /** Selections with field updates: the newest batch not yet marked as sent. (Others close when they print.) */
    get openBatch() {
        const b = this.summary && this.summary.recent && this.summary.recent[0];
        return b && b.status !== 'Sent' && b.status !== 'Skipped' ? b : null;
    }

    get pastBatches() {
        const recent = (this.summary && this.summary.recent) || [];
        // Every batch shows here as soon as it's created, including the open one, with a link to its log record.
        return recent.map((b) => ({
            ...b,
            url: `/lightning/r/${b.id}/view`,
            when: new Date(b.createdDate).toLocaleString(),
            sentText: this.statusText(b)
        }));
    }

    statusText(b) {
        if (b === this.openBatch) return b.hasLetters || b.hasLabels ? 'Printed, not sent yet' : 'Started';
        if (b.status === 'Skipped') return 'Replaced';
        if (!b.sentOn) return b.status;
        return (this.hasFieldUpdates ? 'Sent ' : 'Printed ') + new Date(b.sentOn).toLocaleDateString();
    }

    get hasPastBatches() {
        return this.pastBatches.length > 0;
    }

    get itemWord() {
        return this.hasLetters ? 'letter' : 'label';
    }

    get openBatchCountText() {
        const n = this.openBatch ? this.openBatch.recordCount : 0;
        return `${n} ${this.itemWord}${n === 1 ? '' : 's'}`;
    }

    get openBatchHeading() {
        const b = this.openBatch;
        const printed = b && (b.hasLetters || b.hasLabels);
        return `Batch ${b ? b.name : ''} ${printed ? 'printed' : 'started'}: `;
    }

    /** e.g. "1 matching Contact: 1 letter will print" */
    get willPrintText() {
        const n = this.summary ? this.summary.count : 0;
        const s = this.selected;
        const label = (s && (s.objectLabel || s.objectApiName)) || 'record';
        const plural = n === 1 ? '' : 's';
        return `${n} matching ${label}${plural}: ${n} ${this.itemWord}${plural} will print`;
    }

    /**
     * The batch Print Labels prints: the letters just printed. With field updates, that's the open batch;
     * without, the newest batch until its labels are printed. Labels-only selections make a batch on click.
     */
    get labelsBatch() {
        if (!this.hasLetters) return this.openBatch;
        const open = this.openBatch;
        if (open) return open.hasLetters ? open : null;
        const latest = this.latestBatch;
        return !this.hasFieldUpdates && latest && latest.hasLetters && !latest.hasLabels && latest.status !== 'Skipped' ? latest : null;
    }

    /** Without field updates: the batch just printed, so its labels can still be printed. */
    get justPrinted() {
        return !this.openBatch && this.hasLetters && this.hasLabels ? this.labelsBatch : null;
    }

    get justPrintedText() {
        const b = this.justPrinted;
        if (!b) return '';
        const n = b.recordCount;
        return `Batch ${b.name} printed ${new Date(b.createdDate).toLocaleString()}: ${n} letter${n === 1 ? '' : 's'}. Print its labels below.`;
    }

    /** Where the selection saves letter copies, e.g. "the Contact's Account" or "the Contact"; '' = not saved. */
    get saveTarget() {
        const s = this.selected;
        if (!s || !s.saveTo || !s.letterTemplateId) return '';
        const obj = s.objectLabel || s.objectApiName;
        return s.saveToLabel ? `the ${obj}'s ${s.saveToLabel}` : `the ${obj}`;
    }

    get hasFieldUpdates() {
        const s = this.selected;
        return !!(s && (s.clearField || s.dateField));
    }

    /** No open batch: the first Print click makes one, if anything can be printed. */
    get printBlocked() {
        return this.busy || (!this.openBatch && this.cannotStart);
    }

    get lettersDisabled() {
        return !this.hasLetters || this.printBlocked;
    }

    get labelsDisabled() {
        if (!this.hasLabels || this.busy) return true;
        return this.hasLetters ? !this.labelsBatch : this.printBlocked;
    }

    get markSentDisabled() {
        const b = this.openBatch;
        return this.busy || !this.hasFieldUpdates || !b || !(b.hasLetters || b.hasLabels);
    }

    get printLabelsText() {
        if (!this.hasLabels) return 'Add a label template to this batch selection to print mailing labels too.';
        if (this.hasLetters && !this.labelsBatch) return 'Print the letters first. Labels print for those letters, in the same order.';
        return 'Load the label sheets first. Labels print in the same order as the letters.';
    }

    get printLettersText() {
        if (!this.hasLetters) return 'Add a letter template to this batch selection to print letters too.';
        const target = this.saveTarget;
        if (!target) return 'Opens all letters in one PDF in a new tab.';
        return this.openBatch && this.openBatch.hasLetters
            ? `Opens all letters in one PDF in a new tab. A copy of each letter was already saved to ${target}.`
            : `Opens all letters in one PDF in a new tab and saves a copy of each letter to ${target}.`;
    }

    get openBatchWhen() {
        return this.openBatch ? new Date(this.openBatch.createdDate).toLocaleString() : '';
    }

    get cannotStart() {
        const s = this.summary;
        return this.busy || !s || s.count === 0 || s.tooMany;
    }

    get afterPrintText() {
        const s = this.selected;
        if (!s) return '';
        const parts = [];
        if (s.clearField) parts.push(`clears ${s.clearField}`);
        if (s.dateField) parts.push(`sets ${s.dateField} to today`);
        return `Mark as Sent ${parts.join(' and ')} on the printed records.`;
    }

    get noFieldUpdatesText() {
        return 'No fields to update. To clear or set a field after printing, add it to this batch selection.';
    }

    get introText() {
        const base = 'Print letters (and mailing labels) for everyone in a batch selection';
        const more = "When more records match, they'll be ready to print from the Saved Batch Selection.";
        return this.hasFieldUpdates ? `${base}, then mark the batch as sent. ${more}` : `${base}. ${more}`;
    }

    get showNoFieldUpdates() {
        return !this.hasFieldUpdates;
    }

    get showPreviewButton() {
        return this.summary && !!this.summary.firstRecordId;
    }

    get previewLabel() {
        return this.previewOpen ? 'Hide preview' : 'Preview first letter';
    }

    // ------------------------------------------------------------ actions

    handleSelect(event) {
        event.preventDefault();
        this.select(event.currentTarget.dataset.id);
    }

    async handlePreview() {
        if (this.previewOpen) {
            this.previewOpen = false;
            return;
        }
        const s = this.selected;
        const templateId = s.letterTemplateId || s.labelTemplateId;
        this.busy = true;
        try {
            this._previewHtml = await previewHtml({ templateId, recordId: this.summary.firstRecordId, params: '' });
            this._renderedPreview = null;
            this.previewOpen = true;
        } catch (e) {
            this.toast('Preview failed', errorText(e), 'error');
        } finally {
            this.busy = false;
        }
    }

    async handlePrintOpenLetters() {
        // Without field updates every Print Letters is a new batch: check before printing the same people twice.
        const latest = this.latestBatch;
        if (!this.openBatch && latest && latest.hasLetters && new Date(latest.createdDate).toDateString() === new Date().toDateString()) {
            const ok = await LightningConfirm.open({
                message: `Batch ${latest.name} was already printed today. Print a new batch of everyone who matches now? To print the same letters again, use Print again under Recent batches.`,
                label: 'Print a new batch?',
                theme: 'warning'
            });
            if (!ok) return;
        }
        this.print(LETTERS, true);
    }

    handlePrintOpenLabels() {
        const b = this.labelsBatch;
        if (b && b.hasLabels) {
            this.print(LABELS, false, b.id);
        } else {
            this.print(LABELS, true, b ? b.id : null);
        }
    }

    handlePrintLetters(event) {
        this.print(LETTERS, false, event.currentTarget.dataset.id);
    }

    handlePrintLabels(event) {
        this.print(LABELS, false, event.currentTarget.dataset.id);
    }

    /**
     * Opens the PDF in a new tab. The tab is opened right away (inside the click) so pop-up blockers allow
     * it; the address is filled in once the PDF is ready.
     */
    async print(kind, generate, batchId) {
        const win = window.open('', '_blank');
        if (win) {
            try {
                win.document.write('<p style="font-family:sans-serif;padding:2rem">Preparing your PDF…</p>');
            } catch (ignore) {
                // the blank tab still works without the message
            }
        }
        this.busy = true;
        this.popupUrl = '';
        try {
            let url;
            if (generate) {
                // A Print click with no batch to print freezes the records that match now into a new batch.
                const b = batchId ? this.summary.recent.find((x) => x.id === batchId) : this.openBatch;
                const id = b ? b.id : await startBatch({ selectionId: this.selectedId });
                const already = b && (kind === LETTERS ? b.hasLetters : b.hasLabels);
                const r = already ? await reprintBatch({ batchId: id, kind }) : await renderBatch({ batchId: id, kind });
                url = r.printUrl;
                this.savingToast(r.saving, already);
            } else {
                const r = await reprintBatch({ batchId, kind });
                url = r.printUrl;
                this.savingToast(r.saving, true);
            }
            if (!this.sendToTab(win, url)) {
                this.popupUrl = url;
                this.popupLabel = kind === LABELS ? 'Open labels' : 'Open letters';
            }
            this.summary = await getSummary({ selectionId: this.selectedId });
        } catch (e) {
            closeTab(win);
            this.toast('Could not create the PDF', errorText(e), 'error');
            try {
                this.summary = await getSummary({ selectionId: this.selectedId });
            } catch (ignore) {
                // keep the old summary
            }
        } finally {
            this.busy = false;
        }
    }

    savingToast(n, again) {
        if (!n) return;
        const target = this.saveTarget || 'the records';
        this.toast(
            again ? 'Updating saved letters' : 'Saving letters',
            again
                ? `The ${n} letters saved to ${target} are being updated in the background, as new versions of the same files.`
                : `A copy of each of the ${n} letters is being saved to ${target} in the background. Check Logs if any are missing.`,
            'info'
        );
    }

    /**
     * Points the tab opened during the click at the PDF. Some orgs' Lightning security wraps the tab so its
     * location can't be set; then we close it and try opening the PDF directly. Returns false when no tab
     * could be shown, so the caller can show a link instead.
     */
    sendToTab(win, url) {
        if (win) {
            try {
                if (win.location) {
                    win.location.href = url;
                    return true;
                }
            } catch (ignore) {
                // fall through to opening a new tab
            }
            closeTab(win);
        }
        try {
            return !!window.open(url, '_blank');
        } catch (ignore) {
            return false;
        }
    }

    async handleMarkSent() {
        const b = this.openBatch;
        const ok = await LightningConfirm.open({
            message: `Mark these ${b.recordCount} letters as sent? ${this.afterPrintText} Do this only after they have printed.`,
            label: 'Mark as Sent',
            theme: 'warning'
        });
        if (!ok) return;
        this.busy = true;
        try {
            const n = await markSent({ batchId: b.id });
            const s = this.selected;
            this.toast('Marked as sent', s.clearField || s.dateField ? `${n} records updated.` : 'Batch recorded as sent.', 'success');
            this.summary = await getSummary({ selectionId: this.selectedId });
        } catch (e) {
            this.toast('Could not mark as sent', errorText(e), 'error');
        } finally {
            this.busy = false;
        }
    }

    // ------------------------------------------------------------ editing (admins)

    get editTitle() {
        return this.draft.id ? 'Edit Batch Selection' : 'New Batch Selection';
    }

    get templateChoices() {
        return [{ label: 'None', value: '' }, ...this.templateOptions];
    }

    get clearChoices() {
        return [{ label: 'Nothing', value: '' }, ...this.fieldOptions];
    }

    get saveToChoices() {
        return [
            { label: "Don't save", value: '' },
            { label: `The ${this.draft.objectApiName || 'record'} itself`, value: 'Id' },
            ...this.lookupFieldOptions
        ];
    }

    get noLetterTemplate() {
        return !this.draft.letterTemplateId;
    }

    get dateChoices() {
        return [{ label: 'Nothing', value: '' }, ...this.dateFieldOptions];
    }

    async handleNew() {
        await this.openEditor(emptyDraft());
    }

    async handleEdit() {
        await this.openEditor({ ...this.selected, clearField: this.selected.clearField || '', dateField: this.selected.dateField || '', saveTo: this.selected.saveTo || '' });
    }

    async openEditor(draft) {
        this.draft = draft;
        this.editing = true;
        try {
            if (!this.objectOptions.length) {
                this.objectOptions = await getObjectOptions();
            }
            await this.loadObjectChoices(draft.objectApiName);
        } catch (e) {
            this.toast('Could not load the editor', errorText(e), 'error');
        }
    }

    async loadObjectChoices(objectApiName) {
        this.templateOptions = [];
        this.fieldOptions = [];
        this.dateFieldOptions = [];
        this.lookupFieldOptions = [];
        if (!objectApiName) return;
        const [templates, tree] = await Promise.all([
            getTemplatesForObject({ objectApiName }),
            getFieldTree({ objectApiName })
        ]);
        this.templateOptions = templates.map((t) => ({ label: t.Name, value: t.Id }));
        const fields = tree.fields || [];
        this.fieldOptions = fields
            .filter((f) => CLEARABLE.includes(f.type))
            .map((f) => ({ label: `${f.label} (${f.apiName})`, value: f.apiName }));
        this.dateFieldOptions = fields
            .filter((f) => f.type === 'DATE' || f.type === 'DATETIME')
            .map((f) => ({ label: `${f.label} (${f.apiName})`, value: f.apiName }));
        this.lookupFieldOptions = fields
            .filter((f) => f.type === 'REFERENCE')
            .map((f) => ({ label: `Its ${f.label} (${f.apiName})`, value: f.apiName }));
    }

    handleDraft(event) {
        const field = event.target.dataset.field;
        const value = event.detail.value;
        this.draft = { ...this.draft, [field]: value };
        if (field === 'objectApiName') {
            this.draft = { ...this.draft, filter: '', letterTemplateId: null, labelTemplateId: null, clearField: '', dateField: '', saveTo: '' };
            this.loadObjectChoices(value).catch((e) => this.toast('Could not load fields', errorText(e), 'error'));
        }
    }

    handleFilter(event) {
        this.draft = { ...this.draft, filter: event.detail.value };
    }

    handleCancelEdit() {
        this.editing = false;
    }

    async handleSave() {
        this.busy = true;
        try {
            const d = this.draft;
            const id = await saveSelection({
                selectionJson: JSON.stringify({
                    ...d,
                    letterTemplateId: d.letterTemplateId || null,
                    saveTo: d.letterTemplateId ? d.saveTo : null,
                    labelTemplateId: d.labelTemplateId || null
                })
            });
            this.editing = false;
            this.toast('Saved', `"${d.name}" is saved.`, 'success');
            await this.load(id);
        } catch (e) {
            this.toast('Could not save', errorText(e), 'error');
        } finally {
            this.busy = false;
        }
    }

    async handleDelete() {
        const s = this.selected;
        const ok = await LightningConfirm.open({
            message: `Delete the batch selection "${s.name}"? Past batches stay in Logs.`,
            label: 'Delete batch selection',
            theme: 'warning'
        });
        if (!ok) return;
        this.busy = true;
        try {
            await deleteSelection({ selectionId: s.id });
            this.selectedId = null;
            await this.load();
        } catch (e) {
            this.toast('Could not delete', errorText(e), 'error');
        } finally {
            this.busy = false;
        }
    }

    toast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
