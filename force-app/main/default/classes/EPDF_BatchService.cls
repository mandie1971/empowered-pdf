/**
 * EPDF_BatchService
 * Batch Letters: a batch selection (object + filter + templates) becomes one batch Log that freezes the
 * records in print order. The letters PDF and the labels PDF are both rendered from that Log, so they
 * always match, and Mark as Sent updates only the records that were printed.
 */
public with sharing class EPDF_BatchService {

    /** Most records one batch may hold (PDF size and render time). */
    public static final Integer MAX_BATCH = 500;
    public static final String KIND_LETTERS = 'letters';
    public static final String KIND_LABELS = 'labels';

    public class Filter {
        public String whereClause;
        public String orderBy;
        public Integer rowLimit;
    }

    // ------------------------------------------------------------------ selections

    public static EPDF_Selection__c loadSelection(Id selectionId) {
        List<EPDF_Selection__c> rows = [
            SELECT Id, Name, Object__c, Filter__c, Letter_Template__c, Letter_Template__r.Name,
                   Label_Template__c, Label_Template__r.Name, Clear_Field__c, Date_Field__c, Save_To__c
            FROM EPDF_Selection__c
            WHERE Id = :selectionId
            WITH USER_MODE
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            throw new EPDF_MergeService.EPDFException('That batch selection was not found.');
        }
        return rows[0];
    }

    /** Reads the filter JSON the filter builder saves: {"Contact": {"where": ..., "orderBy": ..., "limit": ...}}. */
    public static Filter parseFilter(String objectApiName, String filterJson) {
        Filter f = new Filter();
        if (String.isBlank(filterJson)) {
            return f;
        }
        Object parsed;
        try {
            parsed = System.JSON.deserializeUntyped(filterJson);
        } catch (Exception e) {
            throw new EPDF_MergeService.EPDFException('The filter is not valid JSON: ' + e.getMessage());
        }
        if (!(parsed instanceof Map<String, Object>)) {
            throw new EPDF_MergeService.EPDFException('The filter must be a JSON object.');
        }
        Map<String, Object> wrapper = (Map<String, Object>) parsed;
        Map<String, Object> entry = null;
        for (String k : wrapper.keySet()) {
            if (k.equalsIgnoreCase(objectApiName) || wrapper.size() == 1) {
                if (wrapper.get(k) instanceof Map<String, Object>) {
                    entry = (Map<String, Object>) wrapper.get(k);
                }
            }
        }
        if (entry == null) {
            return f;
        }
        for (String k : entry.keySet()) {
            String key = k.toLowerCase();
            Object v = entry.get(k);
            if (v == null) {
                continue;
            }
            if (key == 'where') {
                f.whereClause = String.valueOf(v).trim();
            } else if (key == 'orderby') {
                f.orderBy = String.valueOf(v).trim();
            } else if (key == 'limit') {
                f.rowLimit = Integer.valueOf(String.valueOf(v));
            }
        }
        return f;
    }

    /** Ids of the records the selection picks today, in print order (at most MAX_BATCH + 1, to detect overflow). */
    public static List<Id> queryIds(EPDF_Selection__c sel) {
        Schema.SObjectType type = describeObject(sel.Object__c);
        Filter f = parseFilter(sel.Object__c, sel.Filter__c);
        Integer lim = MAX_BATCH + 1;
        if (f.rowLimit != null && f.rowLimit > 0 && f.rowLimit < lim) {
            lim = f.rowLimit;
        }
        Map<String, Object> binds = new Map<String, Object>();
        String soql = 'SELECT Id FROM ' + type.getDescribe().getName() + whereSql(type, f.whereClause, null, binds) +
            ' ORDER BY ' + orderSql(type, f.orderBy) + ' LIMIT ' + lim;
        List<Id> out = new List<Id>();
        try {
            for (SObject r : Database.queryWithBinds(soql, binds, AccessLevel.USER_MODE)) {
                out.add(r.Id);
            }
        } catch (Exception e) {
            throw new EPDF_MergeService.EPDFException('The filter could not run: ' + e.getMessage());
        }
        return out;
    }

    // ------------------------------------------------------------------ batches

    public static EPDF_Log__c loadBatch(Id logId) {
        List<EPDF_Log__c> rows = [
            SELECT Id, Name, CreatedDate, Template__c, Template__r.Name, Status__c, Record_Count__c, Batch_Record_Ids__c,
                   Content_Version_Id__c, Labels_Version_Id__c, Sent_On__c, Error__c,
                   Selection__c, Selection__r.Name, Selection__r.Object__c, Selection__r.Filter__c,
                   Selection__r.Letter_Template__c, Selection__r.Label_Template__c, Selection__r.Clear_Field__c,
                   Selection__r.Date_Field__c, Selection__r.Save_To__c
            FROM EPDF_Log__c
            WHERE Id = :logId
            WITH USER_MODE
            LIMIT 1
        ];
        if (rows.isEmpty() || String.isBlank(rows[0].Batch_Record_Ids__c)) {
            throw new EPDF_MergeService.EPDFException('That batch was not found.');
        }
        return rows[0];
    }

    public static List<Id> recordIds(EPDF_Log__c batch) {
        List<Id> out = new List<Id>();
        for (String s : batch.Batch_Record_Ids__c.split(',')) {
            if (String.isNotBlank(s)) {
                out.add(Id.valueOf(s.trim()));
            }
        }
        return out;
    }

    public static EPDF_Template__c templateFor(EPDF_Log__c batch, String kind) {
        Id templateId = kind == KIND_LABELS
            ? (batch.Selection__r == null ? null : batch.Selection__r.Label_Template__c)
            : batch.Template__c;
        if (templateId == null) {
            throw new EPDF_MergeService.EPDFException(kind == KIND_LABELS
                ? 'This batch selection has no label template.'
                : 'This batch selection has no letter template.');
        }
        return EPDF_MergeService.loadTemplate(templateId);
    }

    /**
     * Mark as Sent: of the batch's records, those that still match the filter get the clear field emptied
     * and the date field set. Records whose request changed since printing (no longer match) are left alone.
     * Returns the number of records updated.
     */
    public static Integer markSent(EPDF_Log__c batch) {
        if (batch.Status__c == 'Sent') {
            throw new EPDF_MergeService.EPDFException('This batch was already marked as sent.');
        }
        EPDF_Selection__c sel = batch.Selection__r;
        Integer updated = 0;
        List<String> errors = new List<String>();
        if (sel != null && (String.isNotBlank(sel.Clear_Field__c) || String.isNotBlank(sel.Date_Field__c))) {
            Schema.SObjectType type = describeObject(sel.Object__c);
            Schema.SObjectField clearField = String.isBlank(sel.Clear_Field__c) ? null : checkClearField(type, sel.Clear_Field__c);
            Schema.SObjectField dateField = String.isBlank(sel.Date_Field__c) ? null : checkDateField(type, sel.Date_Field__c);
            Filter f = parseFilter(sel.Object__c, sel.Filter__c);
            Set<Id> ids = new Set<Id>(recordIds(batch));
            Map<String, Object> binds = new Map<String, Object>{ 'ids' => ids };
            String soql = 'SELECT Id FROM ' + type.getDescribe().getName() + whereSql(type, f.whereClause, 'Id IN :ids', binds);
            List<SObject> rows = Database.queryWithBinds(soql, binds, AccessLevel.USER_MODE);
            List<SObject> changes = new List<SObject>();
            for (SObject r : rows) {
                SObject u = type.newSObject(r.Id);
                if (clearField != null) {
                    Boolean isCheckbox = clearField.getDescribe().getType() == Schema.DisplayType.BOOLEAN;
                    u.put(clearField, isCheckbox ? (Object) false : null);
                }
                if (dateField != null) {
                    Boolean isDate = dateField.getDescribe().getType() == Schema.DisplayType.DATE;
                    u.put(dateField, isDate ? (Object) Date.today() : (Object) Datetime.now());
                }
                changes.add(u);
            }
            List<Database.SaveResult> results = Database.update(changes, false, AccessLevel.USER_MODE);
            for (Integer i = 0; i < results.size(); i++) {
                if (results[i].isSuccess()) {
                    updated++;
                } else if (errors.size() < 20) {
                    errors.add(changes[i].Id + ': ' + results[i].getErrors()[0].getMessage());
                }
            }
        }
        EPDF_Log__c upd = new EPDF_Log__c(Id = batch.Id, Status__c = 'Sent', Sent_On__c = Datetime.now(),
            Error__c = errors.isEmpty() ? null : 'Some records could not be updated:\n' + String.join(errors, '\n'));
        update as user upd;
        return updated;
    }

    /** Save_To__c value meaning "save each letter on the record it was merged from". */
    public static final String SAVE_TO_RECORD = 'Id';

    /**
     * Saves each letter of a batch as its own PDF file, on the record or on a related record (Save_To__c),
     * so a printed-and-mailed letter (e.g. a tax receipt) is also kept on the Account. Runs when the letters
     * are first printed. One queued Log per letter, rendered by EPDF_Queueable. Returns the number of letters queued
     * (0 when the selection doesn't save, or the batch already has saved letters).
     */
    public static Integer saveLetters(EPDF_Log__c batch) {
        EPDF_Selection__c sel = batch.Selection__r;
        if (sel == null || String.isBlank(sel.Save_To__c) || sel.Letter_Template__c == null ||
                [SELECT COUNT() FROM EPDF_Log__c WHERE Batch__c = :batch.Id WITH USER_MODE] > 0) {
            return 0;
        }
        Schema.SObjectType type = describeObject(sel.Object__c);
        Schema.SObjectField parentField = checkSaveToField(type, sel.Save_To__c);
        List<Id> ids = recordIds(batch);
        Map<Id, Id> parentByRecord = new Map<Id, Id>();
        if (parentField != null) {
            String soql = 'SELECT Id, ' + parentField.getDescribe().getName() + ' FROM ' + type.getDescribe().getName() +
                ' WHERE Id IN :ids';
            for (SObject r : Database.queryWithBinds(soql, new Map<String, Object>{ 'ids' => ids }, AccessLevel.USER_MODE)) {
                Object parent = r.get(parentField);
                if (parent != null) {
                    parentByRecord.put(r.Id, (Id) parent);
                }
            }
        }
        List<EPDF_Log__c> logs = new List<EPDF_Log__c>();
        for (Id rid : ids) {
            logs.add(new EPDF_Log__c(
                Batch__c = batch.Id,
                Template__c = sel.Letter_Template__c,
                Record_Id__c = rid,
                // no related record (e.g. a Contact without an Account): keep the letter on the record itself
                Attach_To_Id__c = parentByRecord.get(rid),
                Status__c = 'Queued',
                Send_Email__c = false
            ));
        }
        insert as user logs;
        List<Id> logIds = new List<Id>();
        for (EPDF_Log__c l : logs) {
            logIds.add(l.Id);
        }
        System.enqueueJob(new EPDF_Queueable(logIds));
        return logs.size();
    }

    /**
     * Print again: renders each saved letter again (current template and data) and saves it as a new version
     * of the same file, so the record keeps one, corrected, copy. A batch without saved letters gets them now
     * if its selection saves letters. Returns the number of letters being saved.
     */
    public static Integer refreshLetters(EPDF_Log__c batch) {
        List<EPDF_Log__c> copies = [SELECT Id FROM EPDF_Log__c WHERE Batch__c = :batch.Id WITH USER_MODE];
        if (copies.isEmpty()) {
            return saveLetters(batch);
        }
        List<Id> ids = new List<Id>();
        for (EPDF_Log__c c : copies) {
            c.Status__c = 'Queued';
            c.Error__c = null;
            ids.add(c.Id);
        }
        update as user copies;
        System.enqueueJob(new EPDF_Queueable(ids));
        return copies.size();
    }

    /** True when Mark as Sent has something to do: the selection clears or sets a field. */
    public static Boolean hasFieldUpdates(EPDF_Selection__c sel) {
        return sel != null && (String.isNotBlank(sel.Clear_Field__c) || String.isNotBlank(sel.Date_Field__c));
    }

    // ------------------------------------------------------------------ validation

    public static Schema.SObjectType describeObject(String name) {
        if (String.isBlank(name)) {
            throw new EPDF_MergeService.EPDFException('Choose an object.');
        }
        try {
            return Schema.describeSObjects(new List<String>{ name.trim() })[0].getSObjectType();
        } catch (Exception e) {
            throw new EPDF_MergeService.EPDFException('Unknown object "' + name + '".');
        }
    }

    public static Schema.SObjectField checkClearField(Schema.SObjectType type, String name) {
        Schema.SObjectField f = type.getDescribe().fields.getMap().get(name.trim().toLowerCase());
        if (f == null) {
            throw new EPDF_MergeService.EPDFException('Field "' + name + '" was not found on ' + type + '.');
        }
        Schema.DescribeFieldResult d = f.getDescribe();
        if (!d.isUpdateable() || (!d.isNillable() && d.getType() != Schema.DisplayType.BOOLEAN)) {
            throw new EPDF_MergeService.EPDFException('Field "' + d.getLabel() + '" cannot be cleared.');
        }
        return f;
    }

    public static Schema.SObjectField checkDateField(Schema.SObjectType type, String name) {
        Schema.SObjectField f = type.getDescribe().fields.getMap().get(name.trim().toLowerCase());
        if (f == null) {
            throw new EPDF_MergeService.EPDFException('Field "' + name + '" was not found on ' + type + '.');
        }
        Schema.DescribeFieldResult d = f.getDescribe();
        if (!d.isUpdateable() || (d.getType() != Schema.DisplayType.DATE && d.getType() != Schema.DisplayType.DATETIME)) {
            throw new EPDF_MergeService.EPDFException('"' + d.getLabel() + '" must be an editable date or date/time field.');
        }
        return f;
    }

    /** Save_To__c: "Id" (the record itself, returns null) or a lookup field whose record gets the file. */
    public static Schema.SObjectField checkSaveToField(Schema.SObjectType type, String name) {
        if (name.trim().equalsIgnoreCase(SAVE_TO_RECORD)) {
            return null;
        }
        Schema.SObjectField f = type.getDescribe().fields.getMap().get(name.trim().toLowerCase());
        if (f == null) {
            throw new EPDF_MergeService.EPDFException('Field "' + name + '" was not found on ' + type + '.');
        }
        Schema.DescribeFieldResult d = f.getDescribe();
        if (d.getType() != Schema.DisplayType.REFERENCE || !d.isAccessible()) {
            throw new EPDF_MergeService.EPDFException('"' + d.getLabel() + '" must be a lookup field to save letters to.');
        }
        return f;
    }

    /** The WHERE part: extra (our own condition) plus the selection's filter, checked and rebuilt with binds. */
    private static String whereSql(Schema.SObjectType type, String userWhere, String extra, Map<String, Object> binds) {
        List<String> parts = new List<String>();
        if (String.isNotBlank(extra)) {
            parts.add(extra);
        }
        if (String.isNotBlank(userWhere)) {
            EPDF_FilterSql.Result filter = EPDF_FilterSql.build(type, userWhere, EPDF_FilterSql.BIND_PREFIX, binds, false, 'selection');
            parts.add('(' + filter.soql + ')');
        }
        return parts.isEmpty() ? '' : ' WHERE ' + String.join(parts, ' AND ');
    }

    private static String orderSql(Schema.SObjectType type, String orderBy) {
        if (String.isNotBlank(orderBy)) {
            return EPDF_FilterSql.orderBy(type, orderBy, 'selection') + ', Id';
        }
        Schema.SObjectField nameField = type.getDescribe().fields.getMap().get('name');
        return nameField != null && nameField.getDescribe().isSortable() ? 'Name, Id' : 'CreatedDate, Id';
    }
}
