/**
 * EPDF_Queueable
 * Processes queued EPDF_Log__c rows: render -> PDF -> attach to record -> optional email.
 * Works in chunks and chains itself until every log is processed.
 *
 * Order inside each chunk matters: all PDFs are rendered first (getContentAsPDF is a callout),
 * then files are inserted, then emails are sent, then logs are updated.
 */
public with sharing class EPDF_Queueable implements Queueable, Database.AllowsCallouts {

    public static final Integer CHUNK_SIZE = 20;

    private List<Id> logIds;

    public EPDF_Queueable(List<Id> logIds) {
        this.logIds = logIds;
    }

    public void execute(QueueableContext context) {
        List<Id> chunk = new List<Id>();
        List<Id> rest = new List<Id>();
        for (Integer i = 0; i < logIds.size(); i++) {
            if (i < CHUNK_SIZE) {
                chunk.add(logIds[i]);
            } else {
                rest.add(logIds[i]);
            }
        }
        processLogs(chunk);
        if (!rest.isEmpty() && !Test.isRunningTest()) {
            System.enqueueJob(new EPDF_Queueable(rest));
        }
    }

    public static void processLogs(List<Id> ids) {
        List<EPDF_Log__c> logs = [
            SELECT Id, Template__c, Record_Id__c, Parameters__c, Send_Email__c, Status__c, Content_Version_Id__c,
                   Attach_To_Id__c, Batch__c
            FROM EPDF_Log__c
            WHERE Id IN :ids AND Status__c = 'Queued'
        ];
        if (logs.isEmpty()) {
            return;
        }

        Set<Id> templateIds = new Set<Id>();
        for (EPDF_Log__c log : logs) {
            if (log.Template__c != null) {
                templateIds.add(log.Template__c);
            }
        }
        Map<Id, EPDF_Template__c> templates = EPDF_MergeService.loadTemplates(templateIds);
        Map<Id, String> errors = new Map<Id, String>();
        Map<Id, EPDF_MergeService.RenderResult> rendered = new Map<Id, EPDF_MergeService.RenderResult>();

        // 1. Render merge data per (template, parameters) group — validates the template and loads recipients.
        Map<String, List<EPDF_Log__c>> groups = new Map<String, List<EPDF_Log__c>>();
        for (EPDF_Log__c log : logs) {
            if (!templates.containsKey(log.Template__c)) {
                errors.put(log.Id, 'Template not found.');
                continue;
            }
            String groupKey = log.Template__c + '|' + log.Parameters__c;
            if (!groups.containsKey(groupKey)) {
                groups.put(groupKey, new List<EPDF_Log__c>());
            }
            groups.get(groupKey).add(log);
        }
        for (List<EPDF_Log__c> groupLogs : groups.values()) {
            EPDF_Template__c t = templates.get(groupLogs[0].Template__c);
            Set<Id> recordIds = new Set<Id>();
            for (EPDF_Log__c log : groupLogs) {
                recordIds.add(Id.valueOf(log.Record_Id__c));
            }
            try {
                Map<Id, EPDF_MergeService.RenderResult> results = EPDF_MergeService.render(
                    t, recordIds, EPDF_MergeService.parseParams(groupLogs[0].Parameters__c),
                    EPDF_MergeService.recipientPaths(t)
                );
                for (EPDF_Log__c log : groupLogs) {
                    EPDF_MergeService.RenderResult r = results.get(Id.valueOf(log.Record_Id__c));
                    if (r == null) {
                        errors.put(log.Id, 'Record not found, or the running user cannot see it.');
                    } else {
                        rendered.put(log.Id, r);
                    }
                }
            } catch (Exception e) {
                for (EPDF_Log__c log : groupLogs) {
                    errors.put(log.Id, e.getMessage());
                }
            }
        }

        // 2. Render PDFs (callouts) before any DML.
        Map<Id, Blob> pdfs = new Map<Id, Blob>();
        for (EPDF_Log__c log : logs) {
            // A saved Batch Letters copy with a file is being refreshed (Print again); other logs render once.
            if (errors.containsKey(log.Id) || (log.Content_Version_Id__c != null && log.Batch__c == null)) {
                continue;
            }
            try {
                pdfs.put(log.Id, EPDF_Service.renderPdf(log.Template__c, Id.valueOf(log.Record_Id__c), log.Parameters__c));
            } catch (Exception e) {
                errors.put(log.Id, 'PDF rendering failed: ' + e.getMessage());
            }
        }

        // 3. Save files on the records. A refreshed copy becomes a new version of its existing file.
        Set<Id> oldVersionIds = new Set<Id>();
        for (EPDF_Log__c log : logs) {
            if (pdfs.containsKey(log.Id) && log.Content_Version_Id__c != null) {
                oldVersionIds.add(Id.valueOf(log.Content_Version_Id__c));
            }
        }
        Map<Id, Id> docByVersion = new Map<Id, Id>();
        for (ContentVersion v : [SELECT Id, ContentDocumentId FROM ContentVersion WHERE Id IN :oldVersionIds]) {
            docByVersion.put(v.Id, v.ContentDocumentId);
        }
        List<ContentVersion> files = new List<ContentVersion>();
        List<EPDF_Log__c> fileLogs = new List<EPDF_Log__c>();
        for (EPDF_Log__c log : logs) {
            if (pdfs.containsKey(log.Id)) {
                Id saveOn = Id.valueOf(String.isNotBlank(log.Attach_To_Id__c) ? log.Attach_To_Id__c : log.Record_Id__c);
                ContentVersion cv = EPDF_Service.buildFile(pdfs.get(log.Id), rendered.get(log.Id).fileName, saveOn);
                Id docId = log.Content_Version_Id__c == null ? null : docByVersion.get(Id.valueOf(log.Content_Version_Id__c));
                if (docId != null) {
                    cv.FirstPublishLocationId = null;
                    cv.ContentDocumentId = docId;
                    cv.ReasonForChange = 'Printed again';
                }
                files.add(cv);
                fileLogs.add(log);
            }
        }
        if (!files.isEmpty()) {
            Database.SaveResult[] saved = Database.insert(files, false);
            for (Integer i = 0; i < saved.size(); i++) {
                if (saved[i].isSuccess()) {
                    fileLogs[i].Content_Version_Id__c = saved[i].getId();
                } else {
                    errors.put(fileLogs[i].Id, 'Saving the PDF failed: ' + saved[i].getErrors()[0].getMessage());
                }
            }
        }
        for (EPDF_Log__c log : logs) {
            if (!errors.containsKey(log.Id) && log.Content_Version_Id__c != null) {
                log.Status__c = 'Generated';
            }
        }

        // 4. Email.
        sendEmails(logs, templates, rendered, errors);

        // 5. Save log outcomes.
        for (EPDF_Log__c log : logs) {
            if (errors.containsKey(log.Id)) {
                log.Status__c = 'Failed';
                log.Error__c = String.valueOf(errors.get(log.Id)).left(32000);
            }
        }
        Database.update(logs, false);
    }

    private static void sendEmails(
        List<EPDF_Log__c> logs,
        Map<Id, EPDF_Template__c> templates,
        Map<Id, EPDF_MergeService.RenderResult> rendered,
        Map<Id, String> errors
    ) {
        List<EPDF_Log__c> emailLogs = new List<EPDF_Log__c>();
        Map<Id, Id> recipientByLog = new Map<Id, Id>();
        for (EPDF_Log__c log : logs) {
            if (!log.Send_Email__c || errors.containsKey(log.Id) || log.Content_Version_Id__c == null) {
                continue;
            }
            EPDF_Template__c t = templates.get(log.Template__c);
            Object recipient = EPDF_MergeService.getPathValue(
                rendered.get(log.Id).record, EPDF_MergeService.recipientPath(t)
            );
            if (recipient == null) {
                errors.put(log.Id, 'No recipient found (' + EPDF_MergeService.recipientPath(t) + ' is blank).');
                continue;
            }
            recipientByLog.put(log.Id, Id.valueOf(String.valueOf(recipient)));
            emailLogs.add(log);
        }
        if (emailLogs.isEmpty()) {
            return;
        }

        // Contact checks: email present, not opted out.
        Set<Id> contactIds = new Set<Id>();
        for (Id rid : recipientByLog.values()) {
            if (rid.getSObjectType() == Contact.SObjectType) {
                contactIds.add(rid);
            }
        }
        Map<Id, Contact> contacts = new Map<Id, Contact>(
            [SELECT Id, Email, HasOptedOutOfEmail FROM Contact WHERE Id IN :contactIds]
        );

        Set<String> senderAddresses = new Set<String>();
        for (EPDF_Template__c t : templates.values()) {
            if (String.isNotBlank(t.Org_Wide_Email_Address__c)) {
                senderAddresses.add(t.Org_Wide_Email_Address__c.toLowerCase());
            }
        }
        Map<String, Id> senderIds = new Map<String, Id>();
        if (!senderAddresses.isEmpty()) {
            for (OrgWideEmailAddress owea : [SELECT Id, Address FROM OrgWideEmailAddress WHERE Address IN :senderAddresses]) {
                senderIds.put(owea.Address.toLowerCase(), owea.Id);
            }
        }

        List<Messaging.SingleEmailMessage> messages = new List<Messaging.SingleEmailMessage>();
        List<EPDF_Log__c> messageLogs = new List<EPDF_Log__c>();
        for (EPDF_Log__c log : emailLogs) {
            Id recipientId = recipientByLog.get(log.Id);
            Contact c = contacts.get(recipientId);
            if (recipientId.getSObjectType() == Contact.SObjectType) {
                if (c == null || String.isBlank(c.Email)) {
                    errors.put(log.Id, 'Recipient has no email address.');
                    continue;
                }
                if (c.HasOptedOutOfEmail) {
                    log.Status__c = 'Skipped';
                    log.Recipient_Id__c = recipientId;
                    log.Error__c = 'Recipient has opted out of email. PDF was saved to the record.';
                    continue;
                }
            }
            EPDF_Template__c t = templates.get(log.Template__c);
            EPDF_MergeService.RenderResult r = rendered.get(log.Id);

            Messaging.SingleEmailMessage m = new Messaging.SingleEmailMessage();
            m.setTargetObjectId(recipientId);
            m.setSaveAsActivity(recipientId.getSObjectType() != User.SObjectType);
            m.setSubject(r.emailSubject);
            m.setHtmlBody(r.emailBody);
            m.setEntityAttachments(new List<String>{ log.Content_Version_Id__c });
            String sender = String.isBlank(t.Org_Wide_Email_Address__c) ? null : t.Org_Wide_Email_Address__c.toLowerCase();
            if (sender != null) {
                if (!senderIds.containsKey(sender)) {
                    errors.put(log.Id, 'Org-wide email address ' + t.Org_Wide_Email_Address__c + ' is not set up or not verified.');
                    continue;
                }
                m.setOrgWideEmailAddressId(senderIds.get(sender));
            }
            messages.add(m);
            messageLogs.add(log);
        }
        if (messages.isEmpty()) {
            return;
        }

        try {
            Messaging.reserveSingleEmailCapacity(messages.size());
        } catch (Exception e) {
            for (EPDF_Log__c log : messageLogs) {
                errors.put(log.Id, 'Email capacity unavailable (daily limit reached, or deliverability is off). PDF saved; run again later to send. (' + e.getMessage() + ')');
            }
            return;
        }

        try {
            Messaging.SendEmailResult[] sent = Messaging.sendEmail(messages, false);
            for (Integer i = 0; i < sent.size(); i++) {
                EPDF_Log__c log = messageLogs[i];
                log.Recipient_Id__c = recipientByLog.get(log.Id);
                if (sent[i].isSuccess()) {
                    log.Status__c = 'Emailed';
                    log.Sent_On__c = Datetime.now();
                } else {
                    errors.put(log.Id, 'Email failed: ' + sent[i].getErrors()[0].getMessage());
                }
            }
        } catch (Exception e) {
            for (EPDF_Log__c log : messageLogs) {
                errors.put(log.Id, 'Email failed: ' + e.getMessage());
            }
        }
    }
}
