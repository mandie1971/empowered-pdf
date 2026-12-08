import { LightningElement } from 'lwc';
import { loadScript } from 'lightning/platformResourceLoader';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import LightningConfirm from 'lightning/confirm';
import MAMMOTH from '@salesforce/resourceUrl/mammoth';
import getAllTemplates from '@salesforce/apex/EPDF_Controller.getAllTemplates';
import getTemplate from '@salesforce/apex/EPDF_Controller.getTemplate';
import getObjectOptions from '@salesforce/apex/EPDF_Controller.getObjectOptions';
import saveTemplate from '@salesforce/apex/EPDF_Controller.saveTemplate';
import saveImage from '@salesforce/apex/EPDF_Controller.saveImage';
import previewTemplate from '@salesforce/apex/EPDF_Controller.previewTemplate';
import getOrgWideEmailAddresses from '@salesforce/apex/EPDF_Controller.getOrgWideEmailAddresses';
import getFieldTree from '@salesforce/apex/EPDF_Controller.getFieldTree';
import getImage from '@salesforce/apex/EPDF_Controller.getImage';
import {
    imageIdsIn, toTransfer, buildFile, parseFile, replaceImageIds, fileNameFor
} from './templateTransfer';
import { setSafeHtml } from 'c/epdfSafeHtml';
import { analyzeDocx, expandTabs, prepareImage, PAGE_CSS_MARKER } from './docxStyles';

const NEW_ID = '__new__';
const SELF = '__self__';
const OTHER = '__other__';
const NO_SENDER = '__none__';
const FIELDS = [
    'id', 'name', 'rootObject', 'active', 'description', 'body', 'pageCss',
    'fileNamePattern', 'loopConfig', 'recipientField', 'emailSubject',
    'emailBody', 'orgWideEmailAddress'
];
const BODY_LIMIT = 131072;
const DOCX_LIMIT_BYTES = 3 * 1024 * 1024;
const IMAGE_URL = '/sfc/servlet.shepherd/version/download/';

function emptyTemplate() {
    return {
        id: null, name: '', rootObject: '', active: true, description: '', body: '',
        pageCss: '', fileNamePattern: '', loopConfig: '', recipientField: '',
        emailSubject: '', emailBody: '', orgWideEmailAddress: ''
    };
}

// Mirrors the PDF base CSS (EPDF_MergeService.buildCss) so the preview looks like the PDF.
// SLDS resets paragraph margins, and styles in this component's .css don't reach lwc:dom="manual" content.
const PREVIEW_CSS =
    '<style>' +
    '.epdf-doc { font-family: Arial, Helvetica, sans-serif; font-size: 11pt; line-height: 1.35; color: #222222; }' +
    '.epdf-doc p { margin: 0 0 8px 0; }' +
    '.epdf-doc strong, .epdf-doc b { font-weight: bold; }' +
    '.epdf-doc em, .epdf-doc i { font-style: italic; }' +
    '.epdf-doc table { border-collapse: collapse; width: 100%; }' +
    '.epdf-doc td, .epdf-doc th { padding: 4px 6px; vertical-align: top; text-align: left; }' +
    '.epdf-doc ul, .epdf-doc ol { margin: 0 0 8px 1.5em; }' +
    '.epdf-doc ul { list-style: disc; } .epdf-doc ol { list-style: decimal; }' +
    '.epdf-doc img { max-width: 100%; }' +
    '.epdf-doc { display: flex; flex-direction: column; }' +
    '.epdf-doc > .epdf-footer { order: 1; margin-top: 24px; padding-top: 8px; border-top: 1px dashed #cccccc; font-size: 9pt; }' +
    '.epdf-doc > .epdf-header { margin-bottom: 12px; }' +
    '</style>';

function asDocument(html) {
    return `${PREVIEW_CSS}<div class="epdf-doc">${html}</div>`;
}

/** Empty paragraphs collapse to zero height in HTML; give them a non-breaking space so blank lines survive. */
function keepBlankLines(html) {
    return (html || '').replace(/<p((?:\s[^>]*)?)>(\s|&nbsp;|&#160;)*<\/p>/g, '<p$1>&nbsp;</p>');
}

/** True when Page CSS is empty or was generated from a Word upload (safe to replace). */
function isGeneratedPageCss(css) {
    const v = (css || '').trim();
    return !v || v.startsWith(PAGE_CSS_MARKER) || /^@page \{ margin: [\d.]+in [\d.]+in [\d.]+in [\d.]+in; \}$/.test(v);
}

function errorText(e) {
    return e?.body?.message || e?.message || String(e);
}

export default class EpdfBuilder extends LightningElement {
    tpl = emptyTemplate();
    templates = [];
    objectOptions = [];
    selectedTemplateId = NEW_ID;
    mammothReady = false;
    mammothChecked = false;
    docxBase64;
    docxName;
    imageVersionIds = [];
    warnings = [];
    busy = false;
    errorMessage = '';
    previewRecordId = '';
    previewParams = '';
    mergedHtml = '';
    openSections = ['loops', 'email'];
    emailUse = 'no';
    customUse = 'no';
    senderList = [];
    sendersLoaded = false;
    recipientLookups = [];
    recipientLookupsFor = '';
    recipientOther = false;
    loopUse = 'no';
    loopScope = 'all';
    _stashedLoopConfig = '';
    _renderedRaw;
    _renderedMerged;

    connectedCallback() {
        this.refreshTemplates();
        getOrgWideEmailAddresses()
            .then((opts) => {
                this.senderList = opts;
                this.sendersLoaded = true;
            })
            .catch(() => {
                this.senderList = [];
            });
        getObjectOptions()
            .then((opts) => {
                this.objectOptions = opts;
            })
            .catch((e) => {
                this.errorMessage = errorText(e);
            });
        loadScript(this, MAMMOTH)
            .then(() => {
                this.mammothReady = !!(window.mammoth && window.mammoth.convertToHtml);
            })
            .catch(() => {
                this.mammothReady = false;
            })
            .finally(() => {
                this.mammothChecked = true;
            });
    }

    renderedCallback() {
        const raw = this.template.querySelector('[data-id="raw"]');
        if (raw && this._renderedRaw !== this.tpl.body) {
            setSafeHtml(raw, this.tpl.body
                ? asDocument(this.tpl.body)
                : '<p class="slds-text-color_weak">Upload a .docx to see the template.</p>');
            this._renderedRaw = this.tpl.body;
        }
        const merged = this.template.querySelector('[data-id="merged"]');
        if (merged && this._renderedMerged !== this.mergedHtml) {
            setSafeHtml(merged, this.mergedHtml
                ? asDocument(this.mergedHtml)
                : '<p class="slds-text-color_weak">Enter a sample record Id and click Preview.</p>');
            this._renderedMerged = this.mergedHtml;
        }
    }

    // ---------------------------------------------------------------- getters

    get templateOptions() {
        return [
            { label: '+ New template', value: NEW_ID },
            ...this.templates.map((t) => ({
                label: `${t.name} (${t.rootObject || '?'})${t.active ? '' : ' — inactive'}`,
                value: t.id
            }))
        ];
    }

    get fileNamePlaceholder() {
        return 'Year-End Giving Summary {{$param.year}} - {{LastName}}';
    }



    get loopUseQuestion() {
        return 'Does this template list related records or show totals or counts from them?';
    }

    get loopUseOptions() {
        return [
            { label: 'No. It only uses fields from this record (and its parent records).', value: 'no' },
            { label: 'Yes. It lists related records, totals them, or counts them.', value: 'yes' }
        ];
    }

    get loopScopeOptions() {
        return [
            { label: 'All of them', value: 'all' },
            { label: 'Only some (for example, one year, only won gifts, or the 10 newest)', value: 'some' }
        ];
    }

    get bodyHasLoops() {
        return /\{\{\s*(#each\s|sum\s|count\s)/i.test(this.tpl.body || '');
    }

    get showNoLoopHelp() {
        return this.loopUse === 'no' && !this.bodyHasLoops;
    }

    get showLoopMismatch() {
        return this.loopUse === 'no' && this.bodyHasLoops;
    }

    get showLoopScope() {
        return this.loopUse === 'yes';
    }

    get showLoopFilter() {
        return this.loopUse === 'yes' && this.loopScope === 'some';
    }

    // ---------------------------------------------------------------- email

    get emailUseOptions() {
        return [
            { label: 'Yes. Save it to the record and email it as an attachment.', value: 'yes' },
            { label: 'No. Just save it to the record.', value: 'no' }
        ];
    }

    get showEmailSettings() {
        return this.emailUse === 'yes';
    }

    get needsRootObject() {
        return !this.tpl.rootObject;
    }

    /** Contact, Lead and User records can be emailed directly; any other root needs a Recipient Field. */
    get rootIsRecipient() {
        return ['contact', 'lead', 'user'].includes((this.tpl.rootObject || '').toLowerCase());
    }

    /** "An Account", "A Contact": the Root Object with the right article. */
    get rootWithArticle() {
        const root = this.tpl.rootObject || '';
        return (/^[aeiou]/i.test(root) ? 'An ' : 'A ') + root;
    }

    get recipientRequired() {
        return !this.rootIsRecipient;
    }

    get recipientLabel() {
        return this.rootIsRecipient ? 'Send To' : 'Send To (Contact field)';
    }

    get recipientOptions() {
        const opts = [];
        if (this.rootIsRecipient) {
            opts.push({ label: `This ${this.tpl.rootObject} (default)`, value: SELF });
        }
        this.recipientLookups.forEach((f) => {
            opts.push({ label: `${f.label} (${f.apiName})`, value: f.apiName });
        });
        opts.push({ label: 'Other (type a field path)', value: OTHER });
        return opts;
    }

    get recipientChoice() {
        const v = (this.tpl.recipientField || '').trim();
        if (this.recipientOther) {
            return OTHER;
        }
        if (!v) {
            return this.rootIsRecipient ? SELF : null;
        }
        return this.recipientLookups.some((f) => f.apiName.toLowerCase() === v.toLowerCase())
            ? this.recipientLookups.find((f) => f.apiName.toLowerCase() === v.toLowerCase()).apiName
            : OTHER;
    }

    get showRecipientPath() {
        return this.recipientChoice === OTHER;
    }

    get senderOptions() {
        const opts = [{ label: 'The user who generates it (default)', value: NO_SENDER }];
        this.senderList.forEach((o) => opts.push({ label: o.label, value: o.value }));
        if (this.senderMissing) {
            opts.push({ label: `${this.tpl.orgWideEmailAddress} (not found in this org)`, value: this.tpl.orgWideEmailAddress });
        }
        return opts;
    }

    get senderChoice() {
        return this.tpl.orgWideEmailAddress || NO_SENDER;
    }

    get senderMissing() {
        const v = (this.tpl.orgWideEmailAddress || '').toLowerCase();
        return !!v && this.sendersLoaded && !this.senderList.some((o) => o.value.toLowerCase() === v);
    }

    get subjectPlaceholder() {
        return this.tpl.name || 'Your document';
    }

    /** A saved template with any email setting opens on "Yes". */
    syncEmailAnswer() {
        const t = this.tpl;
        const any = [t.recipientField, t.orgWideEmailAddress, t.emailSubject, t.emailBody]
            .some((v) => (v || '').trim());
        this.emailUse = any ? 'yes' : 'no';
        this.recipientOther = false;
        this.loadRecipientLookups();
    }

    handleEmailUse(event) {
        this.emailUse = event.detail.value;
    }

    handleRecipientChoice(event) {
        const v = event.detail.value;
        if (v === OTHER) {
            this.recipientOther = true;
            return;
        }
        this.recipientOther = false;
        this.tpl = { ...this.tpl, recipientField: v === SELF ? '' : v };
    }

    handleSender(event) {
        const v = event.detail.value;
        this.tpl = { ...this.tpl, orgWideEmailAddress: v === NO_SENDER ? '' : v };
    }

    /** Lookup fields on the Root Object that point to a Contact or Lead: the usual email recipients. */
    async loadRecipientLookups() {
        const root = this.tpl.rootObject;
        if (!root || root === this.recipientLookupsFor) {
            return;
        }
        this.recipientLookupsFor = root;
        try {
            const tree = await getFieldTree({ objectApiName: root });
            if (this.tpl.rootObject !== root) {
                return;
            }
            this.recipientLookups = (tree.fields || []).filter(
                (f) => f.referenceTo === 'Contact' || f.referenceTo === 'Lead'
            );
        } catch (e) {
            this.recipientLookups = [];
        }
    }

    /** Sets the loop questions from a template: a saved filter means "only some"; loop tags alone mean "all". */
    syncLoopAnswers() {
        this._stashedLoopConfig = '';
        if ((this.tpl.loopConfig || '').trim()) {
            this.loopUse = 'yes';
            this.loopScope = 'some';
        } else if (this.bodyHasLoops) {
            this.loopUse = 'yes';
            this.loopScope = 'all';
        } else {
            this.loopUse = 'no';
            this.loopScope = 'all';
        }
    }

    handleLoopConfig(event) {
        this.tpl = { ...this.tpl, loopConfig: event.detail.value };
    }

    get cssExample() {
        return 'td { border-bottom: 1px solid #cccccc; }';
    }

    get customUseOptions() {
        return [
            { label: 'No. Use the layout from my Word document.', value: 'no' },
            { label: 'Yes. Show the CSS and HTML boxes (for admins who know CSS and HTML).', value: 'yes' }
        ];
    }

    get showCustom() {
        return this.customUse === 'yes';
    }

    handleCustomUse(event) {
        this.customUse = event.detail.value;
    }

    /** Opens on "Yes" when the saved Page CSS has more than the layout generated from Word. */
    syncCustomAnswer() {
        this.customUse = isGeneratedPageCss(this.tpl.pageCss) ? 'no' : 'yes';
    }

    handleLoopUse(event) {
        this.loopUse = event.detail.value;
        this.applyLoopFilterVisibility();
    }

    handleLoopScope(event) {
        this.loopScope = event.detail.value;
        this.applyLoopFilterVisibility();
    }

    /** A hidden filter would still apply, so clear it when hidden and bring it back if the user changes their mind. */
    applyLoopFilterVisibility() {
        const current = this.tpl.loopConfig || '';
        if (this.showLoopFilter) {
            if (!current.trim() && this._stashedLoopConfig) {
                this.tpl = { ...this.tpl, loopConfig: this._stashedLoopConfig };
            }
        } else if (current.trim()) {
            this._stashedLoopConfig = current;
            this.tpl = { ...this.tpl, loopConfig: '' };
        }
    }


    get eachTag() {
        return '{{#each}}';
    }

    get sumTag() {
        return '{{sum}}';
    }

    get countTag() {
        return '{{count}}';
    }


    get mammothMissing() {
        return this.mammothChecked && !this.mammothReady;
    }

    get notesTitle() {
        return this.warnings.some((w) => w.key.startsWith('import')) ? 'Import notes' : 'Conversion notes';
    }

    get hasWarnings() {
        return this.warnings.length > 0;
    }

    get bodyLength() {
        return (this.tpl.body || '').length;
    }

    get bodyTooLong() {
        return this.bodyLength > BODY_LIMIT;
    }

    get bodySizeLabel() {
        return `${this.bodyLength.toLocaleString()} of ${BODY_LIMIT.toLocaleString()} characters`;
    }

    get saveDisabled() {
        return this.busy || this.bodyTooLong;
    }

    get pendingUploadLabel() {
        return this.docxName ? `New upload: ${this.docxName} (saved with the template)` : '';
    }

    // ---------------------------------------------------------------- data

    async refreshTemplates() {
        try {
            this.templates = await getAllTemplates();
        } catch (e) {
            this.errorMessage = errorText(e);
        }
    }

    async handleTemplateSelect(event) {
        this.selectedTemplateId = event.detail.value;
        this.resetUploadState();
        this.mergedHtml = '';
        if (this.selectedTemplateId === NEW_ID) {
            this.tpl = emptyTemplate();
            this.syncLoopAnswers();
            this.syncEmailAnswer();
            this.syncCustomAnswer();
            return;
        }
        this.busy = true;
        try {
            const rec = await getTemplate({ templateId: this.selectedTemplateId });
            const next = emptyTemplate();
            FIELDS.forEach((f) => {
                if (rec[f] !== undefined && rec[f] !== null) {
                    next[f] = rec[f];
                }
            });
            this.tpl = next;
            this.syncLoopAnswers();
            this.syncEmailAnswer();
            this.syncCustomAnswer();
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.busy = false;
        }
    }

    handleField(event) {
        const field = event.target.dataset.field;
        const value = event.target.type === 'checkbox' ? event.target.checked : event.detail.value;
        this.tpl = { ...this.tpl, [field]: value };
        if (field === 'rootObject') {
            this.recipientOther = false;
            this.loadRecipientLookups();
        }
    }

    handlePreviewInput(event) {
        this[event.target.dataset.field] = event.detail.value;
    }

    resetUploadState() {
        this.docxBase64 = undefined;
        this.docxName = undefined;
        this.imageVersionIds = [];
        this.warnings = [];
        this.errorMessage = '';
    }

    // ---------------------------------------------------------------- upload

    async handleFile(event) {
        const file = event.target.files && event.target.files[0];
        if (!file) {
            return;
        }
        if (!this.mammothReady) {
            this.errorMessage = 'The mammoth static resource is missing. See the README: replace staticresources/mammoth.js with mammoth.browser.min.js.';
            return;
        }
        this.busy = true;
        this.errorMessage = '';
        try {
            const buffer = await file.arrayBuffer();
            const imageIds = [];
            const baseName = file.name.replace(/\.docx$/i, '');
            const upload = async (base64, contentType) => {
                const id = await saveImage({
                    base64Data: base64,
                    contentType,
                    fileName: `${baseName} image ${imageIds.length + 1}`
                });
                imageIds.push(id);
                return IMAGE_URL + id;
            };
            // Reads Word layout mammoth drops: style spacing, indents, alignment, header, footer, margins.
            const layout = await analyzeDocx(buffer);
            let bodyImageIndex = 0;
            const options = {
                // Keep blank lines from Word: many letters use empty paragraphs for spacing.
                ignoreEmptyParagraphs: false,
                styleMap: layout.styleMap,
                transformDocument: window.mammoth.transforms.paragraph(layout.transformParagraph),
                convertImage: window.mammoth.images.imgElement(async (image) => {
                    // Crop and size like Word (mammoth ignores both).
                    const info = layout.bodyImage(bodyImageIndex++);
                    const raw = new Uint8Array(await image.read());
                    const img = await prepareImage(raw, image.contentType, info);
                    const attrs = { src: await upload(this.toBase64(img.bytes), img.type) };
                    if (img.style) {
                        attrs.style = img.style;
                    }
                    return attrs;
                })
            };
            const result = await window.mammoth.convertToHtml({ arrayBuffer: buffer }, options);
            const finished = await layout.finish(result.value, (bytes, type) => upload(this.toBase64(bytes), type));

            this.imageVersionIds = imageIds;
            this.docxName = file.name;
            this.docxBase64 = file.size <= DOCX_LIMIT_BYTES ? this.toBase64(buffer) : undefined;
            const name = this.tpl.name || file.name.replace(/\.docx$/i, '');
            const next = { ...this.tpl, name: name, body: expandTabs(keepBlankLines(finished.html)) };
            // Use Word's page layout unless the template has Page CSS someone wrote by hand.
            if (finished.pageCss && isGeneratedPageCss(this.tpl.pageCss)) {
                next.pageCss = finished.pageCss;
            }
            this.tpl = next;
            if (this.loopUse === 'no' && this.bodyHasLoops) {
                this.loopUse = 'yes';
            }
            // 'Unrecognised style' notes are informational: those paragraphs convert as normal text.
            this.warnings = (result.messages || [])
                .filter((m) => !/^Unrecognised (paragraph|run|table) style/i.test(m.message))
                .map((m) => m.message)
                .concat(finished.warnings)
                .map((text, i) => ({ key: String(i), text }));
            if (!this.docxBase64) {
                this.warnings = [...this.warnings, { key: 'size', text: 'The .docx is over 3 MB, so the original file will not be attached to the template. The converted HTML is still saved.' }];
            }
            this.toast('Converted', `${file.name} converted to HTML. Review, then save.`, 'success');
        } catch (e) {
            this.errorMessage = `Could not convert the file: ${errorText(e)}`;
        } finally {
            this.busy = false;
        }
    }

    toBase64(buffer) {
        const bytes = new Uint8Array(buffer);
        const chunk = 0x8000;
        let binary = '';
        for (let i = 0; i < bytes.length; i += chunk) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
        }
        return window.btoa(binary);
    }

    // ---------------------------------------------------------------- save & preview

    templatePayload() {
        const out = {};
        FIELDS.forEach((f) => {
            const v = this.tpl[f];
            if (f === 'id' && !v) {
                return;
            }
            out[f] = v === '' ? null : v;
        });
        return JSON.stringify(out);
    }

    async handleSave() {
        if (!this.tpl.name || !this.tpl.rootObject) {
            this.errorMessage = 'Template Name and Root Object are required.';
            return;
        }
        this.busy = true;
        this.errorMessage = '';
        try {
            const id = await saveTemplate({
                templateJson: this.templatePayload(),
                docxBase64: this.docxBase64 || null,
                docxFileName: this.docxName || null,
                imageVersionIds: this.imageVersionIds
            });
            this.tpl = { ...this.tpl, id: id };
            this.selectedTemplateId = id;
            this.resetUploadState();
            await this.refreshTemplates();
            this.toast('Saved', `Template "${this.tpl.name}" saved.`, 'success');
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.busy = false;
        }
    }

    async handlePreview() {
        if (!this.previewRecordId) {
            this.errorMessage = 'Enter a sample record Id to preview.';
            return;
        }
        this.busy = true;
        this.errorMessage = '';
        try {
            this.mergedHtml = await previewTemplate({
                templateJson: this.templatePayload(),
                recordId: this.previewRecordId.trim(),
                params: this.previewParams
            });
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.busy = false;
        }
    }

    // ---------------------------------------------------------------- export & import

    get canExportCurrent() {
        return !!(this.tpl.name && (this.tpl.body || this.tpl.id));
    }

    get exportCurrentDisabled() {
        return !this.canExportCurrent;
    }

    get exportAllDisabled() {
        return this.templates.length === 0;
    }

    handleTransferMenu(event) {
        const action = event.detail.value;
        if (action === 'exportOne') {
            this.exportTemplates([this.tpl], fileNameFor(this.tpl.name));
        } else if (action === 'exportAll') {
            this.exportAll();
        } else if (action === 'import') {
            const input = this.template.querySelector('.import-input');
            input.value = null;
            input.click();
        }
    }

    async exportAll() {
        this.busy = true;
        this.errorMessage = '';
        try {
            const all = [];
            for (const t of this.templates) {
                // eslint-disable-next-line no-await-in-loop
                all.push(await getTemplate({ templateId: t.id }));
            }
            const stamp = new Date().toISOString().slice(0, 10);
            await this.exportTemplates(all, `Empowered PDF templates ${stamp}.epdf.json`);
        } catch (e) {
            this.errorMessage = `Could not export: ${errorText(e)}`;
        } finally {
            this.busy = false;
        }
    }

    /** Builds the export file (with images embedded) and downloads it. */
    async exportTemplates(list, fileName) {
        this.busy = true;
        this.errorMessage = '';
        try {
            const images = {};
            const out = [];
            for (const t of list) {
                const ids = imageIdsIn(t);
                for (const id of ids) {
                    if (!images[id]) {
                        // eslint-disable-next-line no-await-in-loop
                        const img = await getImage({ versionId: id });
                        images[id] = { id, contentType: img.contentType, base64: img.base64Data };
                    }
                }
                out.push(toTransfer(t, ids.map((id) => images[id])));
            }
            const blob = new Blob([buildFile(out)], { type: 'application/json' });
            const url = URL.createObjectURL(blob);
            const a = document.createElement('a');
            a.href = url;
            a.download = fileName;
            a.click();
            setTimeout(() => URL.revokeObjectURL(url), 10000);
            this.toast('Exported', out.length === 1
                ? `"${out[0].name}" exported to ${fileName}.`
                : `${out.length} templates exported to ${fileName}.`, 'success');
        } catch (e) {
            this.errorMessage = `Could not export: ${errorText(e)}`;
        } finally {
            this.busy = false;
        }
    }

    async handleImportFile(event) {
        const file = event.target.files && event.target.files[0];
        if (!file) {
            return;
        }
        this.errorMessage = '';
        let list;
        try {
            list = parseFile(await file.text());
        } catch (e) {
            this.errorMessage = e.message;
            return;
        }
        const existing = (name) =>
            this.templates.find((t) => (t.name || '').toLowerCase() === name.trim().toLowerCase());

        if (list.length === 1) {
            await this.importIntoEditor(list[0], existing(list[0].name));
            return;
        }

        const replacing = list.filter((t) => existing(t.name)).length;
        const ok = await LightningConfirm.open({
            label: `Import ${list.length} templates?`,
            message: replacing
                ? `${replacing} of them have the same name as a template in this org and will replace it. The rest are added as new templates.`
                : 'They are added as new templates.',
            theme: replacing ? 'warning' : 'default'
        });
        if (!ok) {
            return;
        }
        this.busy = true;
        const failed = [];
        let saved = 0;
        for (const t of list) {
            try {
                // eslint-disable-next-line no-await-in-loop
                const { tpl, imageIds } = await this.uploadImages(t);
                const match = existing(t.name);
                const payload = { ...tpl };
                if (match) {
                    payload.id = match.id;
                }
                // eslint-disable-next-line no-await-in-loop
                await saveTemplate({
                    templateJson: JSON.stringify(payload),
                    docxBase64: null,
                    docxFileName: null,
                    imageVersionIds: imageIds
                });
                saved++;
            } catch (e) {
                failed.push(`${t.name}: ${errorText(e)}`);
            }
        }
        await this.refreshTemplates();
        this.busy = false;
        if (failed.length) {
            this.errorMessage = `Imported ${saved} of ${list.length}. Not imported: ${failed.join(' | ')}`;
        } else {
            this.toast('Imported', `${saved} templates imported.`, 'success');
        }
    }

    /** Loads one imported template into the form so the admin can review it before saving. */
    async importIntoEditor(t, match) {
        this.busy = true;
        try {
            const { tpl, imageIds } = await this.uploadImages(t);
            this.resetUploadState();
            this.mergedHtml = '';
            const next = emptyTemplate();
            Object.keys(next).forEach((f) => {
                if (tpl[f] !== undefined && tpl[f] !== null) {
                    next[f] = tpl[f];
                }
            });
            next.id = match ? match.id : null;
            this.tpl = next;
            this.selectedTemplateId = match ? match.id : NEW_ID;
            this.imageVersionIds = imageIds;
            this.syncLoopAnswers();
            this.syncEmailAnswer();
            this.syncCustomAnswer();
            const notes = [];
            if (match) {
                notes.push(`A template named "${match.name}" already exists here. Saving replaces it.`);
            }
            if (next.rootObject && this.objectOptions.length
                && !this.objectOptions.some((o) => o.value.toLowerCase() === next.rootObject.toLowerCase())) {
                notes.push(`The Root Object ${next.rootObject} isn't in this org. Choose another before saving.`);
            }
            notes.push('Imported, not saved yet. Review it, then click Save Template.');
            this.warnings = notes.map((text, i) => ({ key: `import${i}`, text }));
            this.toast('Imported', `"${next.name}" loaded. Review, then save.`, 'success');
        } catch (e) {
            this.errorMessage = `Could not import: ${errorText(e)}`;
        } finally {
            this.busy = false;
        }
    }

    /** Uploads a template's embedded images to this org and repoints its HTML at them. */
    async uploadImages(t) {
        const idMap = {};
        const imageIds = [];
        for (const img of t.images || []) {
            if (img && img.id && img.base64) {
                // eslint-disable-next-line no-await-in-loop
                const newId = await saveImage({
                    base64Data: img.base64,
                    contentType: img.contentType || 'image/png',
                    fileName: `${t.name} image ${imageIds.length + 1}`
                });
                idMap[img.id] = newId;
                imageIds.push(newId);
            }
        }
        const tpl = replaceImageIds(t, idMap);
        delete tpl.images;
        return { tpl, imageIds };
    }

    toast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
