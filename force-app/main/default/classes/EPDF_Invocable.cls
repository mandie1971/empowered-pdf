/**
 * EPDF_Invocable
 * Flow action "Empowered PDF: Generate Document". Bulk-safe: a scheduled flow over thousands of records
 * calls this in batches of up to 200; each batch becomes one EPDF_Log__c per record
 * and one chained Queueable that renders, attaches and (optionally) emails the PDFs.
 *
 * Re-runs are safe: each request has a Run Key (template + record + parameters + email flag).
 * With "Skip If Already Done" (default true) anything already Generated/Emailed is skipped.
 */
global with sharing class EPDF_Invocable {

    global class Request {
        @InvocableVariable(label='Template Name or Id' description='Empowered PDF Template name (portable across orgs) or record Id.' required=true)
        global String template;

        @InvocableVariable(label='Record Id' description='Record of the template\'s Root Object.' required=true)
        global Id recordId;

        @InvocableVariable(label='Parameters' description='name=value pairs separated by semicolons, e.g. year=2025')
        global String parameters;

        @InvocableVariable(label='Email to Recipient' description='Email the PDF to the template\'s recipient (Contact). Default false.')
        global Boolean sendEmail;

        @InvocableVariable(label='Skip If Already Done' description='Skip records already generated/emailed for the same template and parameters. Default true.')
        global Boolean skipIfAlreadyDone;
    }

    global class Result {
        @InvocableVariable(label='Log Id')
        global Id logId;

        @InvocableVariable(label='Status' description='Queued, Skipped or Error')
        global String status;

        @InvocableVariable(label='Message')
        global String message;
    }

    @InvocableMethod(
        label='Empowered PDF: Generate Document'
        description='Merges an Empowered PDF Template with a record, saves the PDF to the record\'s Files and optionally emails it. Runs asynchronously.'
        category='Empowered PDF'
    )
    global static List<Result> generate(List<Request> requests) {
        return process(requests);
    }

    public static List<Result> process(List<Request> requests) {
        List<Result> results = new List<Result>();
        Map<String, EPDF_Template__c> templateCache = new Map<String, EPDF_Template__c>();
        List<String> keys = new List<String>();
        List<EPDF_Log__c> drafts = new List<EPDF_Log__c>();

        // 1. Validate requests and build run keys
        for (Request req : requests) {
            Result r = new Result();
            results.add(r);
            keys.add(null);
            drafts.add(null);
            try {
                if (req.recordId == null) {
                    throw new EPDF_MergeService.EPDFException('Record Id is required.');
                }
                String cacheKey = String.valueOf(req.template).trim().toLowerCase();
                if (!templateCache.containsKey(cacheKey)) {
                    templateCache.put(cacheKey, EPDF_MergeService.loadTemplate(req.template));
                }
                EPDF_Template__c t = templateCache.get(cacheKey);
                String paramsJson = EPDF_MergeService.serializeParams(EPDF_MergeService.parseParams(req.parameters));
                Boolean send = req.sendEmail == true;
                if (send && EPDF_MergeService.recipientPath(t) == null) {
                    throw new EPDF_MergeService.EPDFException('Template "' + t.Name +
                        '" has no Recipient Field, so it cannot be emailed.');
                }
                String key = runKey(t.Id, req.recordId, paramsJson, send);
                keys[keys.size() - 1] = key;
                drafts[drafts.size() - 1] = new EPDF_Log__c(
                    Run_Key__c = key,
                    Template__c = t.Id,
                    Record_Id__c = req.recordId,
                    Parameters__c = paramsJson,
                    Send_Email__c = send,
                    Status__c = 'Queued'
                );
            } catch (Exception e) {
                r.status = 'Error';
                r.message = e.getMessage();
            }
        }

        // 2. Look up earlier runs.
        // System mode on purpose: this is the package's own bookkeeping (duplicate check by Run_Key__c).
        // A safety net: if a flow ever runs this action as a background user without the Empowered PDF
        // permission set, the duplicate check still works. Nothing read here is returned to the user; only the Log Id
        // and status of the user's own request go back to the flow.
        Set<String> keySet = new Set<String>();
        for (String k : keys) {
            if (k != null) {
                keySet.add(k);
            }
        }
        Map<String, EPDF_Log__c> existing = new Map<String, EPDF_Log__c>();
        for (EPDF_Log__c log : [
            SELECT Id, Run_Key__c, Status__c, Content_Version_Id__c, Send_Email__c
            FROM EPDF_Log__c
            WHERE Run_Key__c IN :keySet
            WITH SYSTEM_MODE
        ]) {
            existing.put(log.Run_Key__c, log);
        }

        // 3. Decide what to (re)queue.
        Map<String, EPDF_Log__c> toUpsert = new Map<String, EPDF_Log__c>();
        for (Integer i = 0; i < requests.size(); i++) {
            String key = keys[i];
            if (key == null) {
                continue;
            }
            EPDF_Log__c prior = existing.get(key);
            Boolean skip = requests[i].skipIfAlreadyDone != false;
            String doneStatus = drafts[i].Send_Email__c ? 'Emailed' : 'Generated';
            if (prior != null && skip && prior.Status__c == doneStatus) {
                results[i].status = 'Skipped';
                results[i].logId = prior.Id;
                results[i].message = 'Already ' + doneStatus.toLowerCase() + ' for these parameters.';
                continue;
            }
            EPDF_Log__c log = drafts[i];
            if (prior != null) {
                // the upsert on Run_Key__c updates the prior row; keep an existing PDF when retrying a failed email; regenerate when forced
                log.Content_Version_Id__c = skip ? prior.Content_Version_Id__c : null;
                log.Error__c = null;
            }
            if (!toUpsert.containsKey(key)) {
                toUpsert.put(key, log);
            }
        }

        if (!toUpsert.isEmpty()) {
            List<EPDF_Log__c> rows = toUpsert.values();
            Database.UpsertResult[] saved = Database.upsert(rows, EPDF_Log__c.Run_Key__c, false);
            Map<String, String> saveErrors = new Map<String, String>();
            List<Id> queued = new List<Id>();
            for (Integer i = 0; i < saved.size(); i++) {
                if (saved[i].isSuccess()) {
                    if (rows[i].Status__c == 'Queued') {
                        queued.add(saved[i].getId());
                    }
                } else {
                    saveErrors.put(rows[i].Run_Key__c, saved[i].getErrors()[0].getMessage());
                }
            }
            for (Integer i = 0; i < requests.size(); i++) {
                String key = keys[i];
                if (key == null || results[i].status != null) {
                    continue;
                }
                if (saveErrors.containsKey(key)) {
                    results[i].status = 'Error';
                    results[i].message = saveErrors.get(key);
                } else {
                    results[i].status = 'Queued';
                    results[i].logId = toUpsert.get(key).Id;
                    results[i].message = 'Queued for generation.';
                }
            }
            if (!queued.isEmpty()) {
                System.enqueueJob(new EPDF_Queueable(queued));
            }
        }
        return results;
    }

    @TestVisible
    private static String runKey(Id templateId, Id recordId, String paramsJson, Boolean send) {
        String raw = String.valueOf(templateId) + '|' + String.valueOf(recordId) + '|' + paramsJson + '|' + (send ? 'E' : 'G');
        return EncodingUtil.convertToHex(Crypto.generateDigest('SHA-256', Blob.valueOf(raw)));
    }
}
