import { LightningElement, api, wire } from 'lwc';
import { CloseActionScreenEvent } from 'lightning/actions';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';
import getTemplatesForObject from '@salesforce/apex/EPDF_Controller.getTemplatesForObject';
import getTemplateParams from '@salesforce/apex/EPDF_Controller.getTemplateParams';
import previewHtml from '@salesforce/apex/EPDF_Controller.previewHtml';
import generatePdf from '@salesforce/apex/EPDF_Controller.generatePdf';
import sendByEmail from '@salesforce/apex/EPDF_Controller.sendByEmail';
import { setSafeHtml } from 'c/epdfSafeHtml';

function errorText(e) {
    return e?.body?.message || e?.message || String(e);
}

// Mirrors the PDF base CSS (EPDF_MergeService.buildCss); SLDS resets paragraph margins in lwc:dom="manual" content.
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

export default class EpdfGenerate extends LightningElement {
    @api recordId;
    @api objectApiName;

    templateOptions = [];
    templateId;
    params = [];
    emailIt = false;
    busy = false;
    loaded = false;
    errorMessage = '';
    html = '';
    _renderedHtml;

    @wire(getTemplatesForObject, { objectApiName: '$objectApiName' })
    wiredTemplates({ data, error }) {
        if (data) {
            this.templateOptions = data.map((t) => ({ label: t.Name, value: t.Id }));
            this.loaded = true;
            if (data.length === 1 && !this.templateId) {
                this.selectTemplate(data[0].Id);
            }
        } else if (error) {
            this.errorMessage = errorText(error);
            this.loaded = true;
        }
    }

    renderedCallback() {
        const box = this.template.querySelector('[data-id="preview"]');
        if (box && this._renderedHtml !== this.html) {
            setSafeHtml(box, this.html ? `${PREVIEW_CSS}<div class="epdf-doc">${this.html}</div>` : '');
            this._renderedHtml = this.html;
        }
    }

    get noTemplates() {
        return this.loaded && this.templateOptions.length === 0;
    }

    get hasTemplate() {
        return !!this.templateId;
    }

    get hasPreview() {
        return !!this.html;
    }

    get actionsDisabled() {
        return this.busy || !this.templateId;
    }

    get generateLabel() {
        return this.emailIt ? 'Generate & Email' : 'Generate PDF';
    }

    get paramString() {
        return this.params
            .filter((p) => p.value !== undefined && p.value !== null && String(p.value).trim() !== '')
            .map((p) => `${p.name}=${String(p.value).trim()}`)
            .join(';');
    }

    handleTemplateChange(event) {
        this.selectTemplate(event.detail.value);
    }

    async selectTemplate(id) {
        this.templateId = id;
        this.html = '';
        this.errorMessage = '';
        try {
            const names = await getTemplateParams({ templateId: id });
            const lastYear = String(new Date().getFullYear() - 1);
            this.params = names.map((n) => ({
                key: n,
                name: n,
                label: n.charAt(0).toUpperCase() + n.slice(1),
                value: n === 'year' ? lastYear : ''
            }));
        } catch (e) {
            this.errorMessage = errorText(e);
        }
    }

    handleParamChange(event) {
        const name = event.target.dataset.name;
        this.params = this.params.map((p) => (p.name === name ? { ...p, value: event.detail.value } : p));
    }

    handleEmailToggle(event) {
        this.emailIt = event.target.checked;
    }

    async handlePreview() {
        this.busy = true;
        this.errorMessage = '';
        try {
            this.html = await previewHtml({ templateId: this.templateId, recordId: this.recordId, params: this.paramString });
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.busy = false;
        }
    }

    async handleGenerate() {
        this.busy = true;
        this.errorMessage = '';
        try {
            if (this.emailIt) {
                const status = await sendByEmail({
                    templateId: this.templateId,
                    recordId: this.recordId,
                    params: this.paramString,
                    skipIfAlreadyDone: true
                });
                this.toast('Email queued', `${status} Check Empowered PDF Logs for the result.`, 'success');
            } else {
                await generatePdf({ templateId: this.templateId, recordId: this.recordId, params: this.paramString });
                this.toast('PDF created', 'The PDF was saved to this record\'s Files.', 'success');
                notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
            }
            this.dispatchEvent(new CloseActionScreenEvent());
        } catch (e) {
            this.errorMessage = errorText(e);
        } finally {
            this.busy = false;
        }
    }

    handleCancel() {
        this.dispatchEvent(new CloseActionScreenEvent());
    }

    toast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
