/**
 * EPDF_Controller
 * Apex API for the Empowered PDF Lightning Web Components:
 *   epdfBuilder (upload .docx, configure, save templates)
 *   epdfFieldPicker     (browse fields / relationships, copy merge tags)
 *   epdfGenerate        (record page / quick action: preview, generate, email)
 */
public with sharing class EPDF_Controller {

    public class Option implements Comparable {
        @AuraEnabled public String label;
        @AuraEnabled public String value;
        public Option(String label, String value) {
            this.label = label;
            this.value = value;
        }
        public Integer compareTo(Object other) {
            return label.toLowerCase().compareTo(((Option) other).label.toLowerCase());
        }
    }

    public class FieldInfo implements Comparable {
        @AuraEnabled public String label;
        @AuraEnabled public String apiName;
        @AuraEnabled public String type;
        @AuraEnabled public String relationshipName;
        @AuraEnabled public String referenceTo;
        @AuraEnabled public Boolean filterable;
        public Integer compareTo(Object other) {
            return label.toLowerCase().compareTo(((FieldInfo) other).label.toLowerCase());
        }
    }

    public class ChildInfo implements Comparable {
        @AuraEnabled public String label;
        @AuraEnabled public String relationshipName;
        @AuraEnabled public String childObject;
        public Integer compareTo(Object other) {
            return relationshipName.toLowerCase().compareTo(((ChildInfo) other).relationshipName.toLowerCase());
        }
    }

    public class FieldTree {
        @AuraEnabled public String objectApiName;
        @AuraEnabled public String objectLabel;
        @AuraEnabled public List<FieldInfo> fields = new List<FieldInfo>();
        @AuraEnabled public List<ChildInfo> children = new List<ChildInfo>();
    }

    // ------------------------------------------------------------------ schema

    @AuraEnabled(cacheable=true)
    public static List<Option> getObjectOptions() {
        try {
            List<Option> out = new List<Option>();
            for (Schema.SObjectType st : Schema.getGlobalDescribe().values()) {
                String name = String.valueOf(st);
                if (isNoise(name)) {
                    continue;
                }
                Schema.DescribeSObjectResult d = st.getDescribe(SObjectDescribeOptions.DEFERRED);
                if (!d.isQueryable() || !d.isAccessible() || !d.isCreateable() || d.isCustomSetting()) {
                    continue;
                }
                out.add(new Option(d.getLabel() + ' (' + d.getName() + ')', d.getName()));
            }
            out.sort();
            return out;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled(cacheable=true)
    public static FieldTree getFieldTree(String objectApiName) {
        try {
            Schema.DescribeSObjectResult d = Schema.describeSObjects(new List<String>{ objectApiName })[0];
            FieldTree tree = new FieldTree();
            tree.objectApiName = d.getName();
            tree.objectLabel = d.getLabel();
            for (Schema.SObjectField f : d.fields.getMap().values()) {
                Schema.DescribeFieldResult fd = f.getDescribe();
                if (!fd.isAccessible()) {
                    continue;
                }
                FieldInfo fi = new FieldInfo();
                fi.label = fd.getLabel();
                fi.apiName = fd.getName();
                fi.type = String.valueOf(fd.getType());
                fi.filterable = fd.isFilterable();
                if (fd.getType() == Schema.DisplayType.REFERENCE && fd.getRelationshipName() != null
                    && !fd.getReferenceTo().isEmpty()) {
                    fi.relationshipName = fd.getRelationshipName();
                    fi.referenceTo = String.valueOf(pickReference(fd.getReferenceTo()));
                }
                tree.fields.add(fi);
            }
            tree.fields.sort();
            for (Schema.ChildRelationship cr : d.getChildRelationships()) {
                if (cr.getRelationshipName() == null) {
                    continue;
                }
                Schema.DescribeSObjectResult cd = cr.getChildSObject().getDescribe(SObjectDescribeOptions.DEFERRED);
                if (!cd.isQueryable() || !cd.isAccessible()) {
                    continue;
                }
                ChildInfo ci = new ChildInfo();
                ci.relationshipName = cr.getRelationshipName();
                ci.childObject = cd.getName();
                ci.label = cd.getLabel() + ' via ' + String.valueOf(cr.getField());
                tree.children.add(ci);
            }
            tree.children.sort();
            return tree;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Active picklist values for one field, for the Builder's loop filter conditions. */
    @AuraEnabled(cacheable=true)
    public static List<Option> getPicklistValues(String objectApiName, String fieldApiName) {
        try {
            Schema.DescribeSObjectResult d = Schema.describeSObjects(new List<String>{ objectApiName })[0];
            Schema.SObjectField f = d.fields.getMap().get(fieldApiName);
            if (f == null) {
                throw new EPDF_MergeService.EPDFException('Field ' + objectApiName + '.' + fieldApiName + ' was not found.');
            }
            List<Option> out = new List<Option>();
            for (Schema.PicklistEntry pe : f.getDescribe().getPicklistValues()) {
                if (pe.isActive()) {
                    out.add(new Option(pe.getLabel(), pe.getValue()));
                }
            }
            return out;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Verified org-wide email addresses, for the Builder's "Send From" picklist. */
    @AuraEnabled(cacheable=true)
    public static List<Option> getOrgWideEmailAddresses() {
        try {
            List<Option> out = new List<Option>();
            for (OrgWideEmailAddress o : [
                SELECT Address, DisplayName FROM OrgWideEmailAddress
                WHERE IsVerified = true WITH USER_MODE ORDER BY DisplayName, Address LIMIT 500
            ]) {
                String label = String.isBlank(o.DisplayName) ? o.Address : o.DisplayName + ' <' + o.Address + '>';
                out.add(new Option(label, o.Address));
            }
            return out;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    // ------------------------------------------------------------------ templates

    @AuraEnabled(cacheable=true)
    public static List<EPDF_Template__c> getTemplatesForObject(String objectApiName) {
        try {
            return [
                SELECT Id, Name, Description__c
                FROM EPDF_Template__c
                WHERE Root_Object__c = :objectApiName AND Active__c = true
                WITH USER_MODE
                ORDER BY Name
            ];
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /**
     * Plain shape of a template for the builder LWC. Raw EPDF_Template__c records would carry
     * namespace-prefixed field keys (agncy__Body__c) inside a namespaced package, so the builder
     * only ever sees and sends these namespace-neutral property names.
     */
    public class TemplateDto {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String rootObject;
        @AuraEnabled public Boolean active;
        @AuraEnabled public String description;
        @AuraEnabled public String body;
        @AuraEnabled public String pageCss;
        @AuraEnabled public String fileNamePattern;
        @AuraEnabled public String loopConfig;
        @AuraEnabled public String recipientField;
        @AuraEnabled public String emailSubject;
        @AuraEnabled public String emailBody;
        @AuraEnabled public String orgWideEmailAddress;

        public TemplateDto() {}

        /** Summary for picklists: only the fields getAllTemplates queries. */
        public TemplateDto(Id id, String name, String rootObject, Boolean active) {
            this.id = id;
            this.name = name;
            this.rootObject = rootObject;
            this.active = active;
        }

        public TemplateDto(EPDF_Template__c t) {
            id = t.Id;
            name = t.Name;
            rootObject = t.Root_Object__c;
            active = t.Active__c;
            description = t.Description__c;
            body = t.Body__c;
            pageCss = t.Page_CSS__c;
            fileNamePattern = t.File_Name_Pattern__c;
            loopConfig = t.Loop_Config__c;
            recipientField = t.Recipient_Field__c;
            emailSubject = t.Email_Subject__c;
            emailBody = t.Email_Body__c;
            orgWideEmailAddress = t.Org_Wide_Email_Address__c;
        }

        public EPDF_Template__c toRecord() {
            return new EPDF_Template__c(
                Id = id,
                Name = name,
                Root_Object__c = rootObject,
                Active__c = active == null ? true : active,
                Description__c = description,
                Body__c = body,
                Page_CSS__c = pageCss,
                File_Name_Pattern__c = fileNamePattern,
                Loop_Config__c = loopConfig,
                Recipient_Field__c = recipientField,
                Email_Subject__c = emailSubject,
                Email_Body__c = emailBody,
                Org_Wide_Email_Address__c = orgWideEmailAddress
            );
        }
    }

    private static EPDF_Template__c parseTemplate(String templateJson) {
        if (String.isBlank(templateJson)) {
            throw new EPDF_MergeService.EPDFException('Template data is missing.');
        }
        return ((TemplateDto) System.JSON.deserialize(templateJson, TemplateDto.class)).toRecord();
    }

    @AuraEnabled
    public static List<TemplateDto> getAllTemplates() {
        try {
            List<TemplateDto> out = new List<TemplateDto>();
            for (EPDF_Template__c t : [SELECT Id, Name, Root_Object__c, Active__c FROM EPDF_Template__c WITH USER_MODE ORDER BY Name LIMIT 500]) {
                out.add(new TemplateDto(t.Id, t.Name, t.Root_Object__c, t.Active__c));
            }
            return out;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled
    public static TemplateDto getTemplate(Id templateId) {
        try {
            return new TemplateDto(EPDF_MergeService.loadTemplate(templateId));
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    @AuraEnabled
    public static List<String> getTemplateParams(Id templateId) {
        try {
            return EPDF_MergeService.findParamNames(EPDF_MergeService.loadTemplate(templateId));
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Saves a template. Uploaded .docx is attached to the template; extracted images are linked to it. */
    @AuraEnabled
    public static Id saveTemplate(String templateJson, String docxBase64, String docxFileName, List<Id> imageVersionIds) {
        Savepoint sp = Database.setSavepoint();
        try {
            EPDF_Template__c t = parseTemplate(templateJson);
            if (String.isBlank(t.Name)) {
                throw new EPDF_MergeService.EPDFException('Template Name is required.');
            }
            EPDF_MergeService.validate(t);
            upsert as user t;

            if (String.isNotBlank(docxBase64)) {
                String fileName = String.isBlank(docxFileName) ? t.Name + '.docx' : docxFileName;
                insert as user new ContentVersion(
                    Title = fileName.removeEndIgnoreCase('.docx'),
                    PathOnClient = fileName,
                    VersionData = EncodingUtil.base64Decode(docxBase64),
                    FirstPublishLocationId = t.Id
                );
            }

            if (imageVersionIds != null && !imageVersionIds.isEmpty()) {
                Set<Id> alreadyLinked = new Set<Id>();
                for (ContentDocumentLink l : [SELECT ContentDocumentId FROM ContentDocumentLink WHERE LinkedEntityId = :t.Id WITH USER_MODE]) {
                    alreadyLinked.add(l.ContentDocumentId);
                }
                List<ContentDocumentLink> links = new List<ContentDocumentLink>();
                for (ContentVersion cv : [SELECT ContentDocumentId FROM ContentVersion WHERE Id IN :imageVersionIds WITH USER_MODE]) {
                    if (!alreadyLinked.contains(cv.ContentDocumentId)) {
                        alreadyLinked.add(cv.ContentDocumentId);
                        links.add(new ContentDocumentLink(
                            ContentDocumentId = cv.ContentDocumentId,
                            LinkedEntityId = t.Id,
                            ShareType = 'V',
                            Visibility = 'AllUsers'
                        ));
                    }
                }
                Database.insert(links, false, AccessLevel.USER_MODE);
            }
            return t.Id;
        } catch (Exception e) {
            Database.rollback(sp);
            throw toAura(e);
        }
    }

    /** Stores an image extracted from the .docx; the builder references it by URL in the template HTML. */
    @AuraEnabled
    public static Id saveImage(String base64Data, String contentType, String fileName) {
        try {
            String ext = String.isBlank(contentType) ? 'png' : contentType.substringAfter('/').replace('jpeg', 'jpg');
            String title = String.isBlank(fileName) ? 'epdf-image' : fileName;
            ContentVersion cv = new ContentVersion(
                Title = title,
                PathOnClient = title + '.' + ext,
                VersionData = EncodingUtil.base64Decode(base64Data)
            );
            insert as user cv;
            return cv.Id;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    public class ImageData {
        @AuraEnabled public String contentType;
        @AuraEnabled public String base64Data;
    }

    /** Returns one template image so export files can carry it to another org. */
    @AuraEnabled
    public static ImageData getImage(Id versionId) {
        try {
            List<ContentVersion> rows = [
                SELECT FileExtension, VersionData FROM ContentVersion WHERE Id = :versionId WITH USER_MODE LIMIT 1
            ];
            if (rows.isEmpty()) {
                throw new EPDF_MergeService.EPDFException('Image not found: ' + versionId);
            }
            String ext = String.isBlank(rows[0].FileExtension) ? 'png' : rows[0].FileExtension.toLowerCase();
            ImageData d = new ImageData();
            d.contentType = 'image/' + (ext == 'jpg' ? 'jpeg' : ext == 'svg' ? 'svg+xml' : ext);
            d.base64Data = EncodingUtil.base64Encode(rows[0].VersionData);
            return d;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    // ------------------------------------------------------------------ preview / generate

    @AuraEnabled
    public static String previewHtml(Id templateId, Id recordId, String params) {
        try {
            return renderOne(EPDF_MergeService.loadTemplate(templateId), recordId, params).html;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Preview unsaved template settings from the builder. */
    @AuraEnabled
    public static String previewTemplate(String templateJson, Id recordId, String params) {
        try {
            EPDF_Template__c t = parseTemplate(templateJson);
            return renderOne(t, recordId, params).html;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Generates the PDF now and saves it to the record's Files. Returns the ContentDocumentId. */
    @AuraEnabled
    public static Id generatePdf(Id templateId, Id recordId, String params) {
        try {
            EPDF_Template__c t = EPDF_MergeService.loadTemplate(templateId);
            Map<String, String> p = EPDF_MergeService.parseParams(params);
            EPDF_MergeService.RenderResult r = renderOne(t, recordId, params);
            Blob pdf = EPDF_Service.renderPdf(t.Id, recordId, EPDF_MergeService.serializeParams(p));
            ContentVersion cv = EPDF_Service.buildFile(pdf, r.fileName, recordId);
            insert as user cv;
            return [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id WITH USER_MODE].ContentDocumentId;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    /** Queues generation + email for one record (same path the scheduled flow uses). */
    @AuraEnabled
    public static String sendByEmail(Id templateId, Id recordId, String params, Boolean skipIfAlreadyDone) {
        try {
            EPDF_Invocable.Request req = new EPDF_Invocable.Request();
            req.template = templateId;
            req.recordId = recordId;
            req.parameters = params;
            req.sendEmail = true;
            req.skipIfAlreadyDone = skipIfAlreadyDone;
            EPDF_Invocable.Result res = EPDF_Invocable.process(new List<EPDF_Invocable.Request>{ req })[0];
            if (res.status == 'Error') {
                throw new EPDF_MergeService.EPDFException(res.message);
            }
            return res.status + ': ' + res.message;
        } catch (Exception e) {
            throw toAura(e);
        }
    }

    // ------------------------------------------------------------------ helpers

    private static EPDF_MergeService.RenderResult renderOne(EPDF_Template__c t, Id recordId, String params) {
        if (recordId == null) {
            throw new EPDF_MergeService.EPDFException('Choose a record to preview.');
        }
        Map<Id, EPDF_MergeService.RenderResult> res = EPDF_MergeService.render(
            t, new Set<Id>{ recordId }, EPDF_MergeService.parseParams(params), null
        );
        if (!res.containsKey(recordId)) {
            throw new EPDF_MergeService.EPDFException(
                'Record ' + recordId + ' was not found as a ' + t.Root_Object__c + ', or you cannot see it.');
        }
        return res.get(recordId);
    }

    private static Boolean isNoise(String name) {
        for (String suffix : new List<String>{
            '__Share', '__History', '__Feed', '__mdt', '__e', '__b', '__x', '__Tag', '__ChangeEvent',
            'ChangeEvent', 'History', 'Share', 'Feed'
        }) {
            if (name.endsWith(suffix)) {
                return true;
            }
        }
        return false;
    }

    private static Schema.SObjectType pickReference(List<Schema.SObjectType> refs) {
        for (Schema.SObjectType r : refs) {
            if (r == User.SObjectType) {
                return r;
            }
        }
        return refs[0];
    }

    private static AuraHandledException toAura(Exception e) {
        String msg = e instanceof DmlException ? ((DmlException) e).getDmlMessage(0) : e.getMessage();
        AuraHandledException ae = new AuraHandledException(msg);
        ae.setMessage(msg);
        return ae;
    }
}
