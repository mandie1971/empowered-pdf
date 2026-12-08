/**
 * EPDF_RenderController
 * Controller for the EPDF_Render page (renderAs="pdf").
 * One record:  tid = template Id, rid = record Id, p = parameters JSON.
 * Batch:       bid = batch Log Id, kind = letters | labels. The records come from the Log, in its saved order.
 */
public with sharing class EPDF_RenderController {

    public String html { get; private set; }
    public String css { get; private set; }

    public EPDF_RenderController() {
        Map<String, String> qp = ApexPages.currentPage().getParameters();
        EPDF_Template__c t = null;
        try {
            if (String.isNotBlank(qp.get('bid'))) {
                EPDF_Log__c batch = EPDF_BatchService.loadBatch(Id.valueOf(qp.get('bid')));
                t = EPDF_BatchService.templateFor(batch, qp.get('kind'));
                html = EPDF_MergeService.renderCombined(t, EPDF_BatchService.recordIds(batch));
            } else {
                t = EPDF_MergeService.loadTemplate(qp.get('tid'));
                Id recordId = Id.valueOf(qp.get('rid'));
                Map<Id, EPDF_MergeService.RenderResult> results = EPDF_MergeService.render(
                    t, new Set<Id>{ recordId }, EPDF_MergeService.parseParams(qp.get('p')), null
                );
                if (!results.containsKey(recordId)) {
                    throw new EPDF_MergeService.EPDFException('Record not found, or you do not have access to it.');
                }
                html = results.get(recordId).html;
            }
            // Word soft hyphens print as visible hyphens in the PDF engine.
            html = html.replace('­', '').replace('&shy;', '');
        } catch (Exception e) {
            html = '<p style="color:#b00000;">Document generation error: ' +
                String.valueOf(e.getMessage()).escapeHtml4() + '</p>';
        }
        css = EPDF_MergeService.buildCss(t);
    }
}
