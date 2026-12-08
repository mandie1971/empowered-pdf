/**
 * EPDF_BatchController
 * Server side of the Batch Letters tab (epdfBatch).
 *   1. startBatch   freezes the records the selection picks into a batch Log (DML only)
 *   2. renderBatch  renders the letters or labels PDF from that Log and saves it to the Log's Files
 *                   (rendering counts as a callout, so it runs in its own call, before any DML)
 *                   The first letters render can also save each letter as its own file on the record
 *                   (or its Account), in the background.
 *   3. markSent     clears the request field / stamps the date on the printed records
 */
public with sharing class EPDF_BatchController {

    public class SelectionDto {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String objectApiName;
        @AuraEnabled public String filter;
        @AuraEnabled public Id letterTemplateId;
        @AuraEnabled public String letterTemplateName;
        @AuraEnabled public Id labelTemplateId;
        @AuraEnabled public String labelTemplateName;
        @AuraEnabled public String clearField;
        @AuraEnabled public String dateField;
        @AuraEnabled public String saveTo;
        @AuraEnabled public String objectLabel;
        @AuraEnabled public String saveToLabel;   // e.g. "Account" for AccountId; null = the record itself

        public SelectionDto() {}

        public SelectionDto(EPDF_Selection__c s) {
            id = s.Id;
            name = s.Name;
            objectApiName = s.Object__c;
            filter = s.Filter__c;
            letterTemplateId = s.Letter_Template__c;
            letterTemplateName = s.Letter_Template__r == null ? null : s.Letter_Template__r.Name;
            labelTemplateId = s.Label_Template__c;
            labelTemplateName = s.Label_Template__r == null ? null : s.Label_Template__r.Name;
            clearField = s.Clear_Field__c;
            dateField = s.Date_Field__c;
            saveTo = s.Save_To__c;
            try {
                Schema.SObjectType type = EPDF_BatchService.describeObject(s.Object__c);
                objectLabel = type.getDescribe().getLabel();
                if (String.isNotBlank(saveTo) && !saveTo.equalsIgnoreCase(EPDF_BatchService.SAVE_TO_RECORD)) {
                    Schema.SObjectField f = type.getDescribe().fields.getMap().get(saveTo.toLowerCase());
                    saveToLabel = f == null ? saveTo : f.getDescribe().getLabel().removeEndIgnoreCase(' ID').trim();
                }
            } catch (Exception e) {
                objectLabel = s.Object__c;
            }
        }

        public EPDF_Selection__c toRecord() {
            return new EPDF_Selection__c(
                Id = id,
                Name = name == null ? null : name.trim(),
                Object__c = objectApiName,
                Filter__c = filter,
                Letter_Template__c = letterTemplateId,
                Label_Template__c = labelTemplateId,
                Clear_Field__c = String.isBlank(clearField) ? null : clearField,
                Date_Field__c = String.isBlank(dateField) ? null : dateField,
                Save_To__c = String.isBlank(saveTo) ? null : saveTo
            );
        }
    }

    public class BatchDto {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public Datetime createdDate;
        @AuraEnabled public Integer recordCount;
        @AuraEnabled public String status;
        @AuraEnabled public Boolean hasLetters;
        @AuraEnabled public Boolean hasLabels;
        @AuraEnabled public Datetime sentOn;
        @AuraEnabled public String error;

        public BatchDto(EPDF_Log__c l) {
            id = l.Id;
            name = l.Name;
            createdDate = l.CreatedDate;
            recordCount = l.Record_Count__c == null ? 0 : l.Record_Count__c.intValue();
            status = l.Status__c;
            hasLetters = String.isNotBlank(l.Content_Version_Id__c);
            hasLabels = String.isNotBlank(l.Labels_Version_Id__c);
            sentOn = l.Sent_On__c;
            error = l.Error__c;
        }
    }

    public class Summary {
        @AuraEnabled public Integer count;
        @AuraEnabled public Boolean tooMany;
        @AuraEnabled public Integer maxBatch = EPDF_BatchService.MAX_BATCH;
        @AuraEnabled public Id firstRecordId;
        @AuraEnabled public List<BatchDto> recent = new List<BatchDto>();
    }

    public class RenderResult {
        @AuraEnabled public Id contentVersionId;
        @AuraEnabled public String printUrl;
        @AuraEnabled public Integer saving = 0;   // letters being saved to records in the background
    }

    @AuraEnabled
    public static Boolean canManage() {
        return FeatureManagement.checkPermission('EPDF_Manage_Templates');
    }

    @AuraEnabled
    public static List<SelectionDto> getSelections() {
        try {
            List<SelectionDto> out = new List<SelectionDto>();
            for (EPDF_Selection__c s : [
                SELECT Id, Name, Object__c, Filter__c, Letter_Template__c, Letter_Template__r.Name,
                       Label_Template__c, Label_Template__r.Name, Clear_Field__c, Date_Field__c, Save_To__c
                FROM EPDF_Selection__c
                WITH USER_MODE
                ORDER BY Name
                LIMIT 200
            ]) {
                out.add(new SelectionDto(s));
            }
            return out;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled
    public static Id saveSelection(String selectionJson) {
        try {
            requireManage();
            EPDF_Selection__c s = ((SelectionDto) System.JSON.deserialize(selectionJson, SelectionDto.class)).toRecord();
            if (String.isBlank(s.Name)) {
                throw new EPDF_MergeService.EPDFException('Give the selection a name.');
            }
            Schema.SObjectType type = EPDF_BatchService.describeObject(s.Object__c);
            s.Object__c = type.getDescribe().getName();
            if (s.Letter_Template__c == null && s.Label_Template__c == null) {
                throw new EPDF_MergeService.EPDFException('Choose a letter template, a label template, or both.');
            }
            for (Id tid : new List<Id>{ s.Letter_Template__c, s.Label_Template__c }) {
                if (tid != null) {
                    EPDF_Template__c t = EPDF_MergeService.loadTemplate(tid);
                    if (!s.Object__c.equalsIgnoreCase(t.Root_Object__c)) {
                        throw new EPDF_MergeService.EPDFException('Template "' + t.Name + '" is for ' + t.Root_Object__c +
                            ', not ' + s.Object__c + '.');
                    }
                }
            }
            if (s.Label_Template__c != null && !EPDF_MergeService.isLabelTemplate(EPDF_MergeService.loadTemplate(s.Label_Template__c))) {
                throw new EPDF_MergeService.EPDFException('The label template has no «Next Record» fields, so it would print ' +
                    'one label per page. Use a Word label sheet made with Mailings > Labels.');
            }
            if (String.isNotBlank(s.Clear_Field__c)) {
                s.Clear_Field__c = EPDF_BatchService.checkClearField(type, s.Clear_Field__c).getDescribe().getName();
            }
            if (String.isNotBlank(s.Date_Field__c)) {
                s.Date_Field__c = EPDF_BatchService.checkDateField(type, s.Date_Field__c).getDescribe().getName();
            }
            if (String.isNotBlank(s.Save_To__c)) {
                if (s.Letter_Template__c == null) {
                    throw new EPDF_MergeService.EPDFException('Choose a letter template to save letters to records.');
                }
                Schema.SObjectField parent = EPDF_BatchService.checkSaveToField(type, s.Save_To__c);
                s.Save_To__c = parent == null ? EPDF_BatchService.SAVE_TO_RECORD : parent.getDescribe().getName();
            }
            EPDF_BatchService.queryIds(s);   // throws a readable error if the filter is wrong
            upsert as user s;
            return s.Id;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled
    public static void deleteSelection(Id selectionId) {
        try {
            requireManage();
            delete as user new EPDF_Selection__c(Id = selectionId);
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** How many records the selection picks right now, plus its recent batches. */
    @AuraEnabled
    public static Summary getSummary(Id selectionId) {
        try {
            EPDF_Selection__c sel = EPDF_BatchService.loadSelection(selectionId);
            List<Id> ids = EPDF_BatchService.queryIds(sel);
            Summary s = new Summary();
            s.tooMany = ids.size() > EPDF_BatchService.MAX_BATCH;
            s.count = Math.min(ids.size(), EPDF_BatchService.MAX_BATCH);
            s.firstRecordId = ids.isEmpty() ? null : ids[0];
            for (EPDF_Log__c l : [
                SELECT Id, Name, CreatedDate, Record_Count__c, Status__c, Content_Version_Id__c,
                       Labels_Version_Id__c, Sent_On__c, Error__c
                FROM EPDF_Log__c
                WHERE Selection__c = :selectionId
                WITH USER_MODE
                ORDER BY CreatedDate DESC
                LIMIT 5
            ]) {
                s.recent.add(new BatchDto(l));
            }
            return s;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Freezes today's records into a new batch Log. */
    @AuraEnabled
    public static Id startBatch(Id selectionId) {
        try {
            EPDF_Selection__c sel = EPDF_BatchService.loadSelection(selectionId);
            List<Id> ids = EPDF_BatchService.queryIds(sel);
            if (ids.isEmpty()) {
                throw new EPDF_MergeService.EPDFException('No records match this selection right now.');
            }
            if (ids.size() > EPDF_BatchService.MAX_BATCH) {
                throw new EPDF_MergeService.EPDFException('More than ' + EPDF_BatchService.MAX_BATCH +
                    ' records match. Set "Show at most" in the filter to print them in smaller batches.');
            }
            EPDF_Log__c log = new EPDF_Log__c(
                Selection__c = sel.Id,
                Template__c = sel.Letter_Template__c != null ? sel.Letter_Template__c : sel.Label_Template__c,
                Status__c = 'Queued',
                Record_Count__c = ids.size(),
                Batch_Record_Ids__c = String.join(ids, ',')
            );
            insert as user log;
            return log.Id;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Renders the letters or labels PDF for a batch, saves it to the batch Log, and returns a URL to print it. */
    @AuraEnabled
    public static RenderResult renderBatch(Id batchId, String kind) {
        try {
            String k = kind == EPDF_BatchService.KIND_LABELS ? EPDF_BatchService.KIND_LABELS : EPDF_BatchService.KIND_LETTERS;
            EPDF_Log__c batch = EPDF_BatchService.loadBatch(batchId);
            EPDF_BatchService.templateFor(batch, k);   // readable error when the template is missing

            Blob pdf = EPDF_Service.renderBatchPdf(batch.Id, k);   // callout: before any DML

            String label = (k == EPDF_BatchService.KIND_LABELS ? 'Labels' : 'Letters') + ' - ' +
                (batch.Selection__r == null ? 'Batch' : batch.Selection__r.Name) + ' - ' +
                Date.today().format() + ' (' + batch.Record_Count__c.intValue() + ')';
            ContentVersion cv = EPDF_Service.buildFile(pdf, label, batch.Id);
            insert as user cv;

            EPDF_Log__c upd = new EPDF_Log__c(Id = batch.Id);
            if (k == EPDF_BatchService.KIND_LABELS) {
                upd.Labels_Version_Id__c = cv.Id;
            } else {
                upd.Content_Version_Id__c = cv.Id;
            }
            if (batch.Status__c == 'Queued') {
                // Nothing to update after mailing: the batch is done as soon as it prints.
                Boolean done = !EPDF_BatchService.hasFieldUpdates(batch.Selection__r);
                upd.Status__c = done ? 'Sent' : 'Generated';
                if (done) {
                    upd.Sent_On__c = Datetime.now();
                }
            }
            update as user upd;

            RenderResult r = new RenderResult();
            r.contentVersionId = cv.Id;
            r.printUrl = printUrl(batch.Id, k);
            if (k == EPDF_BatchService.KIND_LETTERS) {
                r.saving = EPDF_BatchService.saveLetters(batch);
            }
            return r;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /**
     * Print again: a URL that shows the batch PDF (rendered from the current template and data) ready to print.
     * Reprinting letters also updates the letters saved on the records.
     */
    @AuraEnabled
    public static RenderResult reprintBatch(Id batchId, String kind) {
        try {
            String k = kind == EPDF_BatchService.KIND_LABELS ? EPDF_BatchService.KIND_LABELS : EPDF_BatchService.KIND_LETTERS;
            EPDF_Log__c batch = EPDF_BatchService.loadBatch(batchId);
            RenderResult r = new RenderResult();
            r.printUrl = printUrl(batch.Id, k);
            if (k == EPDF_BatchService.KIND_LETTERS) {
                r.saving = EPDF_BatchService.refreshLetters(batch);
            }
            return r;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled
    public static Integer markSent(Id batchId) {
        try {
            return EPDF_BatchService.markSent(EPDF_BatchService.loadBatch(batchId));
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    private static String printUrl(Id batchId, String kind) {
        PageReference page = Page.EPDF_Render;
        page.getParameters().put('bid', batchId);
        page.getParameters().put('kind', kind);
        return page.getUrl();
    }

    private static void requireManage() {
        if (!canManage()) {
            throw new EPDF_MergeService.EPDFException('Only Empowered PDF admins (EPDF_Admin permission set) can change batch selections.');
        }
    }

    private static AuraHandledException toAura(Exception e) {
        String msg = e instanceof DmlException ? ((DmlException) e).getDmlMessage(0) : e.getMessage();
        AuraHandledException ae = new AuraHandledException(msg);
        ae.setMessage(msg);
        return ae;
    }
}
