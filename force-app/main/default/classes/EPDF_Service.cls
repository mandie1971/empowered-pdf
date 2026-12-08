/**
 * EPDF_Service
 * Turns a template + record into a PDF (via the EPDF_Render Visualforce page) and a ContentVersion.
 * Note: getContentAsPDF() counts as a callout. Call it before any DML in the same transaction,
 * and only from contexts that allow callouts (Aura/LWC calls, Queueables with Database.AllowsCallouts).
 */
public with sharing class EPDF_Service {

    public static Blob renderPdf(Id templateId, Id recordId, String paramsJson) {
        PageReference page = Page.EPDF_Render;
        page.getParameters().put('tid', templateId);
        page.getParameters().put('rid', recordId);
        if (String.isNotBlank(paramsJson)) {
            page.getParameters().put('p', paramsJson);
        }
        if (Test.isRunningTest()) {
            return Blob.valueOf('%PDF-1.4 test');
        }
        return page.getContentAsPDF();
    }

    /** One PDF for a whole batch: every letter, or every label sheet (kind = letters | labels). */
    public static Blob renderBatchPdf(Id batchLogId, String kind) {
        PageReference page = Page.EPDF_Render;
        page.getParameters().put('bid', batchLogId);
        page.getParameters().put('kind', kind);
        if (Test.isRunningTest()) {
            return Blob.valueOf('%PDF-1.4 test');
        }
        return page.getContentAsPDF();
    }

    public static ContentVersion buildFile(Blob pdf, String fileName, Id recordId) {
        String name = EPDF_MergeService.sanitizeFileName(fileName);
        return new ContentVersion(
            Title = name,
            PathOnClient = name + '.pdf',
            VersionData = pdf,
            FirstPublishLocationId = recordId
        );
    }
}
