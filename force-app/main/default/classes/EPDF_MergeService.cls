/**
 * EPDF_MergeService
 *
 * Merge engine for Empowered PDF templates. Object-agnostic: nothing here knows about
 * NPSP, Nonprofit Cloud or any client. Templates are data (EPDF_Template__c).
 *
 * Tag syntax (inside the template HTML):
 *   {{FieldName}}                      field on the current record
 *   {{Account.Owner.Name}}             parent lookups (up to 5 levels)
 *   {{Amount | currency}}              formatters: currency[:symbol], number[:scale],
 *                                      date[:pattern], upper, lower, default:text, raw
 *   {{#each Opportunities}}...{{/each}} loop over a child relationship ({{else}} = no rows)
 *   {{#if Field}}...{{else}}...{{/if}}  conditional ({{#unless}} also supported)
 *   {{sum Opportunities.Amount}}       total of a child field
 *   {{count Opportunities}}            number of child rows
 *   {{$param.year}}                    runtime parameter
 *   {{$today}} {{$now}} {{$index}}     today, now, 1-based row number inside a loop
 *   {{$root.Name}}                     root record field from inside a loop
 *
 * Child loop filters live on the template (Loop_Config__c JSON) and may use
 * parameters as bind variables, e.g. "CALENDAR_YEAR(CloseDate) = :year".
 */
public with sharing class EPDF_MergeService {

    public class EPDFException extends Exception {}

    public class RenderResult {
        @AuraEnabled public Id recordId;
        @AuraEnabled public String html;
        @AuraEnabled public String fileName;
        @AuraEnabled public String emailSubject;
        @AuraEnabled public String emailBody;
        public SObject record;
    }

    public static final String RECORD_IDS_BIND = 'epdfRecordIds';
    /** Moves to the next record on a label sheet. Word's «Next Record» field is converted to this. */
    public static final String NEXT_TAG = '{{$next}}';
    private static final Pattern WORD_NEXT_PATTERN = Pattern.compile(
        '(?i)(?:\u00AB|&laquo;|&#171;)\\s*Next\\s+Record\\s*(?:\u00BB|&raquo;|&#187;)');
    private static final String TRAILING_EMPTY_PARAGRAPHS =
        '(?is)(</table>)(?:\\s*<p(?:\\s[^>]*)?>(?:\\s|&nbsp;|<br\\s*/?>)*</p>)+\\s*$';
    private static final String DEFAULT_DATE_FORMAT = 'MMMM d, yyyy';
    private static final Pattern TAG_PATTERN = Pattern.compile('(?s)\\{\\{(.*?)\\}\\}');
    private static final Pattern PARAM_REF_PATTERN = Pattern.compile('\\$param\\.([A-Za-z_][A-Za-z0-9_]*)');
    private static final Pattern BIND_PATTERN = Pattern.compile(':\\s*([A-Za-z_][A-Za-z0-9_]*)');
    private static final Pattern PARAM_NAME_PATTERN = Pattern.compile('[A-Za-z_][A-Za-z0-9_]*');
    private static final Set<String> FORMATTERS = new Set<String>{
        'currency', 'number', 'date', 'upper', 'lower', 'default', 'raw'
    };

    // =====================================================================
    // Template loading
    // =====================================================================

    /** Loads a template by Id, or by Name (active templates only). */
    public static EPDF_Template__c loadTemplate(String idOrName) {
        if (String.isBlank(idOrName)) {
            throw new EPDFException('A template Id or name is required.');
        }
        Id templateId = null;
        try {
            templateId = Id.valueOf(idOrName.trim());
        } catch (Exception e) {
            templateId = null;
        }
        List<EPDF_Template__c> rows;
        if (templateId != null && templateId.getSObjectType() == EPDF_Template__c.SObjectType) {
            rows = [
                SELECT Id, Name, Root_Object__c, Body__c, Page_CSS__c, File_Name_Pattern__c, Loop_Config__c,
                       Recipient_Field__c, Email_Subject__c, Email_Body__c, Org_Wide_Email_Address__c,
                       Active__c, Description__c
                FROM EPDF_Template__c
                WHERE Id = :templateId
                WITH USER_MODE
                LIMIT 1
            ];
        } else {
            String name = idOrName.trim();
            rows = [
                SELECT Id, Name, Root_Object__c, Body__c, Page_CSS__c, File_Name_Pattern__c, Loop_Config__c,
                       Recipient_Field__c, Email_Subject__c, Email_Body__c, Org_Wide_Email_Address__c,
                       Active__c, Description__c
                FROM EPDF_Template__c
                WHERE Name = :name AND Active__c = true
                WITH USER_MODE
                ORDER BY LastModifiedDate DESC
                LIMIT 1
            ];
        }
        if (rows.isEmpty()) {
            throw new EPDFException('Template "' + idOrName + '" was not found (or is inactive).');
        }
        return rows[0];
    }

    public static Map<Id, EPDF_Template__c> loadTemplates(Set<Id> templateIds) {
        return new Map<Id, EPDF_Template__c>([
            SELECT Id, Name, Root_Object__c, Body__c, Page_CSS__c, File_Name_Pattern__c, Loop_Config__c,
                   Recipient_Field__c, Email_Subject__c, Email_Body__c, Org_Wide_Email_Address__c,
                   Active__c, Description__c
            FROM EPDF_Template__c
            WHERE Id IN :templateIds
            WITH USER_MODE
        ]);
    }

    // =====================================================================
    // Public API
    // =====================================================================

    /**
     * Renders the template for each record. One SOQL query for all records.
     * extraRootPaths: additional root fields to load (e.g. the recipient lookup).
     */
    public static Map<Id, RenderResult> render(
        EPDF_Template__c t, Set<Id> recordIds, Map<String, String> rawParams, Set<String> extraRootPaths
    ) {
        Prepared p = prepare(t, extraRootPaths);
        Map<String, Object> params = coerceParams(rawParams);
        Map<Id, RenderResult> out = new Map<Id, RenderResult>();
        for (SObject rec : queryRows(p, recordIds, params)) {
            Ctx c = new Ctx(rec, rec, params, null);
            RenderResult r = new RenderResult();
            r.recordId = rec.Id;
            r.record = rec;
            r.html = renderNodes(p.body, c, p.plan, true);

            String fn = p.fileName.isEmpty()
                ? (String.isBlank(t.Name) ? 'Document' : t.Name) + ' ' + Datetime.now().format('yyyy-MM-dd')
                : renderNodes(p.fileName, c, p.plan, false);
            r.fileName = sanitizeFileName(fn);

            r.emailSubject = p.subject.isEmpty()
                ? (String.isBlank(t.Name) ? 'Your document' : t.Name)
                : renderNodes(p.subject, c, p.plan, false).trim();
            r.emailBody = p.emailBody.isEmpty()
                ? '<p>Please find your document attached.</p>'
                : renderNodes(p.emailBody, c, p.plan, true);
            out.put(rec.Id, r);
        }
        return out;
    }

    private static List<SObject> queryRows(Prepared p, Set<Id> recordIds, Map<String, Object> params) {
        Map<String, Object> binds = new Map<String, Object>{ RECORD_IDS_BIND => recordIds };
        String soql = buildQuery(p, params, binds, true);
        try {
            return Database.queryWithBinds(soql, binds, AccessLevel.USER_MODE);
        } catch (Exception e) {
            throw new EPDFException('Template query failed: ' + e.getMessage() + ' | SOQL: ' + soql);
        }
    }

    /** True when the template is a label sheet: Word's «Next Record» (or {{$next}}) moves to the next record. */
    public static Boolean isLabelTemplate(EPDF_Template__c t) {
        String body = t == null ? null : normalizeHtml(t.Body__c);
        return body != null && body.contains(NEXT_TAG);
    }

    /**
     * Renders many records into one document, in the order given.
     * Letters: one copy of the template per record, each starting on a new page.
     * Label sheets: the body is split at each «Next Record»; each piece takes the next record, and the
     * whole sheet repeats until every record is placed. Unused labels on the last sheet are left blank.
     */
    public static String renderCombined(EPDF_Template__c t, List<Id> recordIds) {
        if (recordIds == null || recordIds.isEmpty()) {
            throw new EPDFException('There are no records to print.');
        }
        Prepared p = prepare(t, null);
        Map<String, Object> params = new Map<String, Object>();
        Map<Id, SObject> rows = new Map<Id, SObject>(queryRows(p, new Set<Id>(recordIds), params));
        List<SObject> ordered = new List<SObject>();
        for (Id rid : recordIds) {
            if (rows.containsKey(rid)) {
                ordered.add(rows.get(rid));
            }
        }
        if (ordered.isEmpty()) {
            throw new EPDFException('None of the records were found, or you cannot see them.');
        }

        List<String> pages = new List<String>();
        String body = normalizeHtml(t.Body__c);
        if (body.contains(NEXT_TAG)) {
            List<List<Node>> slots = new List<List<Node>>();
            for (String piece : body.split(Pattern.quote(NEXT_TAG), -1)) {
                slots.add(parse(piece));
            }
            Integer perPage = slots.size();
            for (Integer start = 0; start < ordered.size(); start += perPage) {
                List<String> sheet = new List<String>();
                for (Integer j = 0; j < perPage; j++) {
                    Integer i = start + j;
                    if (i < ordered.size()) {
                        SObject rec = ordered[i];
                        sheet.add(renderNodes(slots[j], new Ctx(rec, rec, params, null), p.plan, true));
                    } else {
                        sheet.add(blankLabel(renderNodes(slots[j], new Ctx(ordered[0], ordered[0], params, null), p.plan, true)));
                    }
                }
                // Word always ends a document with a paragraph; after a full-page label table it would spill
                // onto an extra blank page, so empty paragraphs after the last table are dropped.
                pages.add(String.join(sheet, '').replaceAll(TRAILING_EMPTY_PARAGRAPHS, '$1'));
            }
        } else {
            for (SObject rec : ordered) {
                pages.add(renderNodes(p.body, new Ctx(rec, rec, params, null), p.plan, true));
            }
        }
        List<String> out = new List<String>();
        for (Integer i = 0; i < pages.size(); i++) {
            out.add((i == 0 ? '<div class="epdf-doc">' : '<div class="epdf-doc" style="page-break-before: always;">') +
                pages[i] + '</div>');
        }
        return String.join(out, '');
    }

    /** Keeps a label's table structure but drops its text and images, so unused labels print empty. */
    @TestVisible
    private static String blankLabel(String html) {
        String s = html.replaceAll('(?i)<img[^>]*>', '');
        return s.replaceAll('(?s)(^|>)[^<]+', '$1');
    }

    /** Parses the template and runs its query with no records. Throws a readable error if anything is wrong. */
    public static void validate(EPDF_Template__c t) {
        if (String.isNotBlank(t.Page_CSS__c) && t.Page_CSS__c.toLowerCase().contains('</style')) {
            throw new EPDFException('Page CSS may not contain "</style".');
        }
        Prepared p = prepare(t, recipientPaths(t));
        Map<String, Object> binds = new Map<String, Object>{ RECORD_IDS_BIND => new Set<Id>() };
        String soql = buildQuery(p, new Map<String, Object>(), binds, false);
        try {
            Database.queryWithBinds(soql, binds, AccessLevel.USER_MODE);
        } catch (Exception e) {
            throw new EPDFException('Template query is invalid: ' + e.getMessage() + ' | SOQL: ' + soql);
        }
    }

    /** Parameter names a template expects ($param.x tags and :x binds in loop filters). */
    public static List<String> findParamNames(EPDF_Template__c t) {
        Set<String> names = new Set<String>();
        for (String src : new List<String>{
            normalizeHtml(t.Body__c), t.File_Name_Pattern__c, t.Email_Subject__c, normalizeHtml(t.Email_Body__c)
        }) {
            if (String.isBlank(src)) {
                continue;
            }
            Matcher m = PARAM_REF_PATTERN.matcher(src);
            while (m.find()) {
                names.add(m.group(1).toLowerCase());
            }
        }
        for (Map<String, Object> cfg : parseLoopConfig(t.Loop_Config__c).values()) {
            Object w = cfg.get('where');
            if (w == null) {
                continue;
            }
            Matcher m = BIND_PATTERN.matcher(String.valueOf(w));
            while (m.find()) {
                names.add(m.group(1).toLowerCase());
            }
        }
        List<String> out = new List<String>(names);
        out.sort();
        return out;
    }

    /** Path from the root record to the Contact/Lead/User to email. Null when not configured. */
    public static String recipientPath(EPDF_Template__c t) {
        if (t == null) {
            return null;
        }
        if (String.isNotBlank(t.Recipient_Field__c)) {
            return t.Recipient_Field__c.trim();
        }
        String root = String.isBlank(t.Root_Object__c) ? '' : t.Root_Object__c.trim().toLowerCase();
        return (root == 'contact' || root == 'lead' || root == 'user') ? 'Id' : null;
    }

    public static Set<String> recipientPaths(EPDF_Template__c t) {
        String path = recipientPath(t);
        return path == null ? new Set<String>() : new Set<String>{ path };
    }

    /** Parses "year=2025; region=West" or a JSON object into lowercase-keyed string params. */
    public static Map<String, String> parseParams(String raw) {
        Map<String, String> out = new Map<String, String>();
        if (String.isBlank(raw)) {
            return out;
        }
        String s = raw.trim();
        if (s.startsWith('{')) {
            Object parsed;
            try {
                parsed = System.JSON.deserializeUntyped(s);
            } catch (Exception e) {
                throw new EPDFException('Parameters are not valid JSON: ' + e.getMessage());
            }
            Map<String, Object> m = (Map<String, Object>) parsed;
            for (String k : m.keySet()) {
                putParam(out, k, m.get(k) == null ? null : String.valueOf(m.get(k)));
            }
        } else {
            for (String pair : s.split('[;\\n]')) {
                if (String.isBlank(pair)) {
                    continue;
                }
                if (!pair.contains('=')) {
                    throw new EPDFException('Parameter "' + pair.trim() + '" must look like name=value.');
                }
                putParam(out, pair.substringBefore('=').trim(), pair.substringAfter('=').trim());
            }
        }
        return out;
    }

    /** Stable JSON (sorted keys) used for URLs and duplicate-detection keys. */
    public static String serializeParams(Map<String, String> params) {
        JSONGenerator g = System.JSON.createGenerator(false);
        g.writeStartObject();
        if (params != null) {
            List<String> keys = new List<String>(params.keySet());
            keys.sort();
            for (String k : keys) {
                if (params.get(k) == null) {
                    g.writeNullField(k);
                } else {
                    g.writeStringField(k, params.get(k));
                }
            }
        }
        g.writeEndObject();
        return g.getAsString();
    }

    /** Base PDF CSS plus the template's own CSS. */
    public static String buildCss(EPDF_Template__c t) {
        String base =
            '@page { size: letter; margin: 0.75in; }\n' +
            // Helvetica has bold and italic in the PDF engine; Arial Unicode MS does not (use it in Page CSS for non-Latin text).
            // margin: 0 because the PDF engine adds 8px on each side by default, which narrows the text
            // column so lines that fill Word's width wrap early.
            'body { margin: 0; font-family: Helvetica, sans-serif; font-size: 11pt; line-height: 1.35; color: #222222; }\n' +
            'p { margin: 0 0 8px 0; }\n' +
            'table { border-collapse: collapse; width: 100%; }\n' +
            'td, th { padding: 4px 6px; vertical-align: top; text-align: left; }\n' +
            'img { max-width: 100%; }\n' +
            // Word footers converted by the builder repeat at the bottom of every page.
            '.epdf-footer { position: running(epdfFooter); font-size: 9pt; }\n' +
            '@page { @bottom-center { content: element(epdfFooter); vertical-align: top; } }\n' +
            '.epdf-header { margin-bottom: 12px; }\n';
        // "<" is never needed in CSS rules; escaping it (as the CSS escape \3C) means Page CSS can never close the <style> tag.
        return (t == null || String.isBlank(t.Page_CSS__c)) ? base : base + t.Page_CSS__c.replace('<', '\\3C ');
    }

    /** Reads a dotted path from a record, e.g. "Account.Owner.Name". */
    public static Object getPathValue(SObject rec, String path) {
        if (rec == null || String.isBlank(path)) {
            return null;
        }
        List<String> segs = path.trim().split('\\.');
        SObject cur = rec;
        for (Integer i = 0; i < segs.size() - 1; i++) {
            cur = cur.getSObject(segs[i].trim());
            if (cur == null) {
                return null;
            }
        }
        return cur.get(segs[segs.size() - 1].trim());
    }

    /** Applies a formatter chain such as "currency" or "date:MMMM d, yyyy". */
    @TestVisible
    private static String formatValue(Object v, String spec) {
        return formatValue(v, parseField('x|' + spec).formatters);
    }

    public static String sanitizeFileName(String name) {
        String s = String.isBlank(name) ? '' : name.replaceAll('[\\\\/:*?"<>|\\r\\n\\t]+', '-').trim();
        return String.isBlank(s) ? 'Document' : s.left(200);
    }

    // =====================================================================
    // Preparation: parse + query plan
    // =====================================================================

    private class Prepared {
        public Plan plan;
        public List<Node> body;
        public List<Node> fileName;
        public List<Node> subject;
        public List<Node> emailBody;
        public Map<String, Map<String, Object>> loopConfig;
    }

    private class Plan {
        public Schema.SObjectType rootType;
        public String rootObject;
        public Set<String> rootFields = new Set<String>{ 'Id' };
        public Map<String, Set<String>> loopFields = new Map<String, Set<String>>();   // rel (lower) -> fields
        public Map<String, String> loopNames = new Map<String, String>();              // rel (lower) -> API name
        public Map<String, Schema.SObjectType> loopTypes = new Map<String, Schema.SObjectType>();
    }

    private static Prepared prepare(EPDF_Template__c t, Set<String> extraRootPaths) {
        if (t == null) {
            throw new EPDFException('Template is required.');
        }
        if (String.isBlank(t.Root_Object__c)) {
            throw new EPDFException('Template "' + t.Name + '" has no Root Object.');
        }
        Prepared p = new Prepared();
        p.plan = new Plan();
        p.plan.rootType = describeObject(t.Root_Object__c);
        p.plan.rootObject = p.plan.rootType.getDescribe().getName();

        p.body = parse(normalizeHtml(t.Body__c));
        p.fileName = parse(t.File_Name_Pattern__c);
        p.subject = parse(t.Email_Subject__c);
        p.emailBody = parse(normalizeHtml(t.Email_Body__c));

        collect(p.body, p.plan, null);
        collect(p.fileName, p.plan, null);
        collect(p.subject, p.plan, null);
        collect(p.emailBody, p.plan, null);
        if (extraRootPaths != null) {
            for (String path : extraRootPaths) {
                if (String.isNotBlank(path)) {
                    addPath(p.plan, null, path);
                }
            }
        }
        p.loopConfig = parseLoopConfig(t.Loop_Config__c);
        return p;
    }

    private static void collect(List<Node> nodes, Plan plan, String loopRel) {
        for (Node n : nodes) {
            if (n instanceof FieldNode) {
                addExpr(plan, ((FieldNode) n).expr, loopRel);
            } else if (n instanceof BlockNode) {
                BlockNode b = (BlockNode) n;
                if (b.kind == 'each') {
                    if (loopRel != null) {
                        throw new EPDFException('Nested loops are not supported: {{#each ' + b.expr +
                            '}} is inside {{#each ' + plan.loopNames.get(loopRel) + '}}.');
                    }
                    String rel = ensureLoop(plan, b.expr);
                    collect(b.body, plan, rel);
                    collect(b.elseBody, plan, null);
                } else {
                    addExpr(plan, b.expr, loopRel);
                    collect(b.body, plan, loopRel);
                    collect(b.elseBody, plan, loopRel);
                }
            }
        }
    }

    private static void addExpr(Plan plan, String expr, String loopRel) {
        String lower = expr.toLowerCase();
        if (lower.startsWith('$param.') || lower == '$today' || lower == '$now' || lower == '$index' || lower == '$next') {
            return;
        }
        if (lower.startsWith('$root.')) {
            addPath(plan, null, expr.substring(6));
            return;
        }
        if (lower.startsWith('$')) {
            throw new EPDFException('Unknown special tag "{{' + expr + '}}". Use $param.name, $today, $now, $index, $next or $root.Field.');
        }
        if (lower.startsWith('sum ') || lower.startsWith('count ')) {
            if (loopRel != null) {
                throw new EPDFException('"{{' + expr + '}}" must be placed outside {{#each}} blocks.');
            }
            String spec = expr.substringAfter(' ').trim();
            if (lower.startsWith('count ')) {
                ensureLoop(plan, spec);
                return;
            }
            if (!spec.contains('.')) {
                throw new EPDFException('Use {{sum Relationship.Field}} — got "{{' + expr + '}}".');
            }
            String rel = ensureLoop(plan, spec.substringBefore('.'));
            addPath(plan, rel, spec.substringAfter('.'));
            return;
        }
        if (loopRel == null && !expr.contains('.') && childRelationships(plan.rootType).containsKey(lower)) {
            ensureLoop(plan, expr);   // e.g. {{#if Opportunities}}
            return;
        }
        addPath(plan, loopRel, expr);
    }

    private static void addPath(Plan plan, String loopRel, String path) {
        Schema.SObjectType type = loopRel == null ? plan.rootType : plan.loopTypes.get(loopRel);
        String canonical = validatePath(type, path);
        if (loopRel == null) {
            plan.rootFields.add(canonical);
        } else {
            plan.loopFields.get(loopRel).add(canonical);
        }
    }

    private static String ensureLoop(Plan plan, String relName) {
        String lower = relName.trim().toLowerCase();
        if (plan.loopNames.containsKey(lower)) {
            return lower;
        }
        Schema.ChildRelationship cr = childRelationships(plan.rootType).get(lower);
        if (cr == null) {
            throw new EPDFException('Unknown child relationship "' + relName.trim() + '" on ' + plan.rootObject +
                '. Use the field picker to copy the exact relationship name.');
        }
        plan.loopNames.put(lower, cr.getRelationshipName());
        plan.loopTypes.put(lower, cr.getChildSObject());
        plan.loopFields.put(lower, new Set<String>{ 'Id' });
        return lower;
    }

    private static String buildQuery(Prepared p, Map<String, Object> params, Map<String, Object> binds, Boolean strict) {
        List<String> selects = new List<String>(p.plan.rootFields);
        for (String rel : p.plan.loopFields.keySet()) {
            String sub = '(SELECT ' + String.join(new List<String>(p.plan.loopFields.get(rel)), ', ') +
                ' FROM ' + p.plan.loopNames.get(rel);
            Map<String, Object> cfg = p.loopConfig.get(rel);
            if (cfg != null) {
                String whereClause = cfg.get('where') == null ? null : String.valueOf(cfg.get('where'));
                if (String.isNotBlank(whereClause)) {
                    // Checked and rebuilt with bind variables; see EPDF_FilterSql.
                    EPDF_FilterSql.Result filter = EPDF_FilterSql.build(
                        p.plan.loopTypes.get(rel), whereClause, EPDF_FilterSql.BIND_PREFIX + selects.size(), binds,
                        true, p.plan.loopNames.get(rel)
                    );
                    for (String name : filter.paramNames) {
                        if (name.equalsIgnoreCase(RECORD_IDS_BIND)) {
                            throw new EPDFException('":' + RECORD_IDS_BIND + '" is reserved.');
                        }
                        Boolean has = params.containsKey(name.toLowerCase());
                        if (!has && strict) {
                            throw new EPDFException('The ' + p.plan.loopNames.get(rel) + ' filter uses :' + name +
                                ' but no "' + name + '" parameter was provided (e.g. ' + name + '=2025).');
                        }
                        binds.put(name, has ? params.get(name.toLowerCase()) : null);
                    }
                    sub += ' WHERE ' + filter.soql;
                }
                String orderBy = cfg.get('orderby') == null ? null : String.valueOf(cfg.get('orderby'));
                if (String.isNotBlank(orderBy)) {
                    sub += ' ORDER BY ' + EPDF_FilterSql.orderBy(p.plan.loopTypes.get(rel), orderBy, p.plan.loopNames.get(rel));
                }
                Object lim = cfg.get('limit');
                if (lim != null) {
                    sub += ' LIMIT ' + Integer.valueOf(String.valueOf(lim));
                }
            }
            selects.add(sub + ')');
        }
        return 'SELECT ' + String.join(selects, ', ') + ' FROM ' + p.plan.rootObject +
            ' WHERE Id IN :' + RECORD_IDS_BIND;
    }

    private static Map<String, Map<String, Object>> parseLoopConfig(String configJson) {
        Map<String, Map<String, Object>> out = new Map<String, Map<String, Object>>();
        if (String.isBlank(configJson)) {
            return out;
        }
        Object parsed;
        try {
            parsed = System.JSON.deserializeUntyped(configJson);
        } catch (Exception e) {
            throw new EPDFException('Loop Config is not valid JSON: ' + e.getMessage());
        }
        if (!(parsed instanceof Map<String, Object>)) {
            throw new EPDFException('Loop Config must be a JSON object keyed by relationship name.');
        }
        Map<String, Object> m = (Map<String, Object>) parsed;
        for (String k : m.keySet()) {
            if (!(m.get(k) instanceof Map<String, Object>)) {
                throw new EPDFException('Loop Config for "' + k + '" must be an object like {"where": "...", "orderBy": "...", "limit": 200}.');
            }
            Map<String, Object> loopEntry = (Map<String, Object>) m.get(k);
            Map<String, Object> lowered = new Map<String, Object>();
            for (String ik : loopEntry.keySet()) {
                lowered.put(ik.toLowerCase(), loopEntry.get(ik));
            }
            out.put(k.trim().toLowerCase(), lowered);
        }
        return out;
    }

    // =====================================================================
    // Schema helpers (cached per transaction)
    // =====================================================================

    private static Map<String, Schema.SObjectType> objectCache = new Map<String, Schema.SObjectType>();
    private static Map<String, Map<String, Schema.SObjectField>> fieldCache = new Map<String, Map<String, Schema.SObjectField>>();
    private static Map<String, Map<String, Schema.DescribeFieldResult>> relCache = new Map<String, Map<String, Schema.DescribeFieldResult>>();
    private static Map<String, Map<String, Schema.ChildRelationship>> childCache = new Map<String, Map<String, Schema.ChildRelationship>>();

    private static Schema.SObjectType describeObject(String name) {
        String key = name.trim().toLowerCase();
        if (!objectCache.containsKey(key)) {
            try {
                objectCache.put(key, Schema.describeSObjects(new List<String>{ name.trim() })[0].getSObjectType());
            } catch (Exception e) {
                throw new EPDFException('Unknown object "' + name + '".');
            }
        }
        return objectCache.get(key);
    }

    private static Map<String, Schema.SObjectField> fieldMap(Schema.SObjectType t) {
        String key = String.valueOf(t);
        if (!fieldCache.containsKey(key)) {
            fieldCache.put(key, t.getDescribe().fields.getMap());
        }
        return fieldCache.get(key);
    }

    private static Map<String, Schema.DescribeFieldResult> relationshipMap(Schema.SObjectType t) {
        String key = String.valueOf(t);
        if (!relCache.containsKey(key)) {
            Map<String, Schema.DescribeFieldResult> m = new Map<String, Schema.DescribeFieldResult>();
            for (Schema.SObjectField f : fieldMap(t).values()) {
                Schema.DescribeFieldResult d = f.getDescribe();
                if (d.getType() == Schema.DisplayType.REFERENCE && d.getRelationshipName() != null
                    && !d.getReferenceTo().isEmpty()) {
                    m.put(d.getRelationshipName().toLowerCase(), d);
                }
            }
            relCache.put(key, m);
        }
        return relCache.get(key);
    }

    private static Map<String, Schema.ChildRelationship> childRelationships(Schema.SObjectType t) {
        String key = String.valueOf(t);
        if (!childCache.containsKey(key)) {
            Map<String, Schema.ChildRelationship> m = new Map<String, Schema.ChildRelationship>();
            for (Schema.ChildRelationship cr : t.getDescribe().getChildRelationships()) {
                if (cr.getRelationshipName() != null) {
                    m.put(cr.getRelationshipName().toLowerCase(), cr);
                }
            }
            childCache.put(key, m);
        }
        return childCache.get(key);
    }

    private static String validatePath(Schema.SObjectType type, String path) {
        List<String> segs = path.trim().split('\\.');
        if (segs.size() > 6) {
            throw new EPDFException('"' + path + '" goes more than 5 lookups deep.');
        }
        List<String> out = new List<String>();
        Schema.SObjectType cur = type;
        for (Integer i = 0; i < segs.size(); i++) {
            String seg = segs[i].trim();
            if (i == segs.size() - 1) {
                Schema.SObjectField f = fieldMap(cur).get(seg.toLowerCase());
                if (f == null) {
                    throw new EPDFException('Unknown field "' + seg + '" on ' + String.valueOf(cur) +
                        ' (in "{{' + path + '}}").');
                }
                out.add(f.getDescribe().getName());
            } else {
                Schema.DescribeFieldResult rel = relationshipMap(cur).get(seg.toLowerCase());
                if (rel == null) {
                    throw new EPDFException('Unknown lookup "' + seg + '" on ' + String.valueOf(cur) +
                        ' (in "{{' + path + '}}"). Use the relationship name, e.g. Account not AccountId.');
                }
                out.add(rel.getRelationshipName());
                cur = pickReference(rel.getReferenceTo());
            }
        }
        return String.join(out, '.');
    }

    private static Schema.SObjectType pickReference(List<Schema.SObjectType> refs) {
        if (refs.size() == 1) {
            return refs[0];
        }
        for (Schema.SObjectType r : refs) {
            if (r == User.SObjectType) {
                return r;
            }
        }
        return refs[0];
    }

    // =====================================================================
    // HTML normalisation (Word -> mammoth -> HTML quirks)
    // =====================================================================

    @TestVisible
    private static String normalizeHtml(String html) {
        if (String.isBlank(html)) {
            return html;
        }
        // 0. Word's «Next Record» field (label sheets) becomes {{$next}}.
        html = WORD_NEXT_PATTERN.matcher(html).replaceAll('{{\\$next}}');

        // 1. Canonicalise every {{tag}}: strip formatting tags Word split it with, decode entities, straighten quotes.
        Matcher m = TAG_PATTERN.matcher(html);
        List<String> parts = new List<String>();
        Integer last = 0;
        while (m.find()) {
            parts.add(html.substring(last, m.start()));
            parts.add('{{' + cleanTag(m.group(1)) + '}}');
            last = m.end();
        }
        parts.add(html.substring(last));
        String s = String.join(parts, '');

        // 2. A paragraph that holds only a block tag ({{#each X}}, {{/each}}, {{else}}...) is unwrapped,
        //    so block tags typed on their own line don't leave empty paragraphs behind.
        s = s.replaceAll(
            '(?is)<p(?:\\s[^>]*)?>\\s*(?:<(?:strong|em|b|i|u|span)(?:\\s[^>]*)?>\\s*)*' +
            '(\\{\\{(?:#[^}]*|/[^}]*|else)\\}\\})' +
            '\\s*(?:</(?:strong|em|b|i|u|span)>\\s*)*</p>',
            '$1');

        // 3. A loop that starts and ends inside one table row repeats the whole row.
        return hoistRowLoops(s);
    }

    private static String cleanTag(String raw) {
        String s = raw.replaceAll('<[^>]*>', '');
        s = s.replace('&nbsp;', ' ').replace('&#160;', ' ').replace('\u00a0', ' ');
        s = s.unescapeHtml4();
        s = s.replace('\u201c', '"').replace('\u201d', '"').replace('\u2018', '\'').replace('\u2019', '\'');
        return s.replaceAll('\\s+', ' ').trim();
    }

    private static String hoistRowLoops(String html) {
        String s = html;
        Integer pos = 0;
        while (true) {
            Integer i = s.indexOf('{{#each ', pos);
            if (i < 0) {
                break;
            }
            Integer tagEnd = s.indexOf('}}', i) + 2;
            Integer trOpen = s.lastIndexOf('<tr', i);
            Integer trCloseBefore = s.lastIndexOf('</tr>', i);
            Integer trClose = s.indexOf('</tr>', i);
            Integer endTag = s.indexOf('{{/each}}', tagEnd);
            Integer nextEach = s.indexOf('{{#each ', tagEnd);
            Boolean insideRow = trOpen >= 0 && trOpen > trCloseBefore && trClose > 0;
            Boolean closesInRow = endTag > 0 && endTag < trClose && (nextEach < 0 || nextEach > endTag);
            if (insideRow && closesInRow) {
                String openTag = s.substring(i, tagEnd);
                String row = s.substring(trOpen, trClose + 5);
                row = row.replace(openTag, '').replace('{{/each}}', '');
                String rebuilt = openTag + row + '{{/each}}';
                s = s.substring(0, trOpen) + rebuilt + s.substring(trClose + 5);
                pos = trOpen + rebuilt.length();
            } else {
                pos = tagEnd;
            }
        }
        return s;
    }

    // =====================================================================
    // Parser
    // =====================================================================

    private abstract class Node {}

    private class TextNode extends Node {
        public String text;
        public TextNode(String text) {
            this.text = text;
        }
    }

    private class FieldNode extends Node {
        public String expr;
        public List<List<String>> formatters = new List<List<String>>();
        public Boolean isRaw() {
            for (List<String> f : formatters) {
                if (f[0] == 'raw') {
                    return true;
                }
            }
            return false;
        }
        /** $param values can come from a URL or a flow, so they are always escaped, even with |raw. */
        public Boolean isParam() {
            return expr != null && expr.trim().toLowerCase().startsWith('$param.');
        }
    }

    private class BlockNode extends Node {
        public String kind;   // each | if | unless
        public String expr;
        public List<Node> body = new List<Node>();
        public List<Node> elseBody = new List<Node>();
        public Boolean inElse = false;
        public List<Node> current() {
            return inElse ? elseBody : body;
        }
    }

    private static List<Node> parse(String src) {
        List<Node> root = new List<Node>();
        if (String.isBlank(src)) {
            return root;
        }
        List<BlockNode> stack = new List<BlockNode>();
        Matcher m = TAG_PATTERN.matcher(src);
        Integer last = 0;
        while (m.find()) {
            if (m.start() > last) {
                addNode(root, stack, new TextNode(src.substring(last, m.start())));
            }
            last = m.end();
            String tag = cleanTag(m.group(1));
            if (tag.startsWith('#')) {
                String kw = tag.substringBefore(' ').substring(1).toLowerCase();
                String expr = tag.contains(' ') ? tag.substringAfter(' ').trim() : '';
                if (kw != 'each' && kw != 'if' && kw != 'unless') {
                    throw new EPDFException('Unknown block "{{' + tag + '}}". Use #each, #if or #unless.');
                }
                if (String.isBlank(expr)) {
                    throw new EPDFException('"{{' + tag + '}}" needs a field or relationship name.');
                }
                BlockNode b = new BlockNode();
                b.kind = kw;
                b.expr = expr;
                addNode(root, stack, b);
                stack.add(b);
            } else if (tag.startsWith('/')) {
                String kw = tag.substring(1).trim().toLowerCase();
                if (stack.isEmpty() || stack[stack.size() - 1].kind != kw) {
                    throw new EPDFException('Unexpected "{{' + tag + '}}"' +
                        (stack.isEmpty() ? '.' : ' — expected {{/' + stack[stack.size() - 1].kind + '}}.'));
                }
                stack.remove(stack.size() - 1);
            } else if (tag.toLowerCase() == 'else') {
                if (stack.isEmpty()) {
                    throw new EPDFException('"{{else}}" must be inside {{#if}}, {{#unless}} or {{#each}}.');
                }
                stack[stack.size() - 1].inElse = true;
            } else if (String.isNotBlank(tag)) {
                addNode(root, stack, parseField(tag));
            }
        }
        if (last < src.length()) {
            addNode(root, stack, new TextNode(src.substring(last)));
        }
        if (!stack.isEmpty()) {
            BlockNode open = stack[stack.size() - 1];
            throw new EPDFException('"{{#' + open.kind + ' ' + open.expr + '}}" is missing its {{/' + open.kind + '}}.');
        }
        return root;
    }

    private static void addNode(List<Node> root, List<BlockNode> stack, Node n) {
        if (stack.isEmpty()) {
            root.add(n);
        } else {
            stack[stack.size() - 1].current().add(n);
        }
    }

    private static FieldNode parseField(String tag) {
        FieldNode f = new FieldNode();
        List<String> parts = tag.split('\\|');
        f.expr = parts[0].trim();
        if (String.isBlank(f.expr)) {
            throw new EPDFException('Empty merge tag "{{' + tag + '}}".');
        }
        for (Integer i = 1; i < parts.size(); i++) {
            String p = parts[i].trim();
            if (String.isBlank(p)) {
                continue;
            }
            String name = (p.contains(':') ? p.substringBefore(':') : p).trim().toLowerCase();
            String arg = p.contains(':') ? p.substringAfter(':').trim() : null;
            if (arg != null && arg.length() >= 2 &&
                ((arg.startsWith('"') && arg.endsWith('"')) || (arg.startsWith('\'') && arg.endsWith('\'')))) {
                arg = arg.substring(1, arg.length() - 1);
            }
            if (!FORMATTERS.contains(name)) {
                throw new EPDFException('Unknown formatter "' + name + '" in "{{' + tag + '}}". Use: ' +
                    String.join(new List<String>(FORMATTERS), ', ') + '.');
            }
            f.formatters.add(new List<String>{ name, arg });
        }
        return f;
    }

    // =====================================================================
    // Renderer
    // =====================================================================

    private class Ctx {
        public SObject rec;
        public SObject root;
        public Map<String, Object> params;
        public Integer index;
        public Ctx(SObject rec, SObject root, Map<String, Object> params, Integer index) {
            this.rec = rec;
            this.root = root;
            this.params = params;
            this.index = index;
        }
    }

    private static String renderNodes(List<Node> nodes, Ctx c, Plan plan, Boolean html) {
        List<String> out = new List<String>();
        for (Node n : nodes) {
            if (n instanceof TextNode) {
                out.add(((TextNode) n).text);
            } else if (n instanceof FieldNode) {
                FieldNode f = (FieldNode) n;
                String s = formatValue(resolve(f.expr, c, plan), f.formatters);
                if (html && (!f.isRaw() || f.isParam())) {
                    s = s.escapeHtml4().replace('\r\n', '\n').replace('\n', '<br/>');
                }
                out.add(s);
            } else {
                BlockNode b = (BlockNode) n;
                if (b.kind == 'each') {
                    List<SObject> kids = childRows(c.rec, plan, b.expr);
                    if (kids.isEmpty()) {
                        out.add(renderNodes(b.elseBody, c, plan, html));
                    }
                    Integer i = 0;
                    for (SObject k : kids) {
                        i++;
                        out.add(renderNodes(b.body, new Ctx(k, c.root, c.params, i), plan, html));
                    }
                } else {
                    Boolean truth = isTruthy(resolve(b.expr, c, plan));
                    if (b.kind == 'unless') {
                        truth = !truth;
                    }
                    out.add(renderNodes(truth ? b.body : b.elseBody, c, plan, html));
                }
            }
        }
        return String.join(out, '');
    }

    private static List<SObject> childRows(SObject rec, Plan plan, String rel) {
        String apiName = plan.loopNames.get(rel.trim().toLowerCase());
        List<SObject> kids = apiName == null ? null : rec.getSObjects(apiName);
        return kids == null ? new List<SObject>() : kids;
    }

    private static Object resolve(String expr, Ctx c, Plan plan) {
        String lower = expr.toLowerCase();
        if (lower.startsWith('$param.')) {
            return c.params.get(lower.substring(7));
        }
        if (lower == '$today') {
            return Date.today();
        }
        if (lower == '$now') {
            return Datetime.now();
        }
        if (lower == '$index') {
            return c.index;
        }
        if (lower == '$next') {
            return null;
        }
        if (lower.startsWith('$root.')) {
            return getPathValue(c.root, expr.substring(6));
        }
        if (lower.startsWith('sum ')) {
            String spec = expr.substring(4).trim();
            String field = spec.substringAfter('.');
            Decimal total = 0;
            for (SObject k : childRows(c.rec, plan, spec.substringBefore('.'))) {
                Decimal d = toDecimal(getPathValue(k, field));
                if (d != null) {
                    total += d;
                }
            }
            return total;
        }
        if (lower.startsWith('count ')) {
            return childRows(c.rec, plan, expr.substring(6).trim()).size();
        }
        if (c.index == null && plan.loopNames.containsKey(lower)) {
            return childRows(c.rec, plan, lower);
        }
        return getPathValue(c.rec, expr);
    }

    private static Boolean isTruthy(Object v) {
        if (v == null) {
            return false;
        }
        if (v instanceof Boolean) {
            return (Boolean) v;
        }
        if (v instanceof String) {
            return String.isNotBlank((String) v);
        }
        if (v instanceof List<SObject>) {
            return !((List<SObject>) v).isEmpty();
        }
        if (v instanceof Decimal || v instanceof Integer || v instanceof Long || v instanceof Double) {
            Decimal d = toDecimal(v);
            return d != null && d != 0;
        }
        return true;
    }

    // =====================================================================
    // Formatting
    // =====================================================================

    private static String formatValue(Object v, List<List<String>> fmts) {
        Object cur = v;
        for (List<String> f : fmts) {
            String name = f[0];
            String arg = f[1];
            switch on name {
                when 'currency' {
                    cur = formatNumber(toDecimal(cur), 2, String.isBlank(arg) ? '$' : arg);
                }
                when 'number' {
                    cur = formatNumber(toDecimal(cur), String.isBlank(arg) ? null : Integer.valueOf(arg), '');
                }
                when 'date' {
                    cur = formatDate(cur, arg);
                }
                when 'upper' {
                    cur = cur == null ? null : asString(cur).toUpperCase();
                }
                when 'lower' {
                    cur = cur == null ? null : asString(cur).toLowerCase();
                }
                when 'default' {
                    if (String.isBlank(asString(cur))) {
                        cur = arg;
                    }
                }
                when else {
                    // 'raw' only affects escaping
                }
            }
        }
        return asString(cur);
    }

    private static String formatNumber(Decimal d, Integer scale, String symbol) {
        if (d == null) {
            return null;
        }
        Decimal x = scale == null ? d : d.setScale(scale, System.RoundingMode.HALF_UP);
        Boolean negative = x < 0;
        String plain = x.abs().toPlainString();
        String intPart = plain.contains('.') ? plain.substringBefore('.') : plain;
        String frac = plain.contains('.') ? plain.substringAfter('.') : '';
        List<String> chars = new List<String>();
        Integer n = intPart.length();
        for (Integer i = 0; i < n; i++) {
            if (i > 0 && Math.mod(n - i, 3) == 0) {
                chars.add(',');
            }
            chars.add(intPart.substring(i, i + 1));
        }
        return (negative ? '-' : '') + (symbol == null ? '' : symbol) + String.join(chars, '') +
            (frac.length() > 0 ? '.' + frac : '');
    }

    private static String formatDate(Object v, String pattern) {
        if (v == null) {
            return null;
        }
        String pat = String.isBlank(pattern) ? DEFAULT_DATE_FORMAT : pattern;
        if (v instanceof Date) {
            Date d = (Date) v;
            return Datetime.newInstance(d.year(), d.month(), d.day(), 12, 0, 0).format(pat);
        }
        if (v instanceof Datetime) {
            return ((Datetime) v).format(pat);
        }
        String s = String.valueOf(v);
        try {
            Date d = Date.valueOf(s);
            return Datetime.newInstance(d.year(), d.month(), d.day(), 12, 0, 0).format(pat);
        } catch (Exception e) {
            return s;
        }
    }

    private static String asString(Object v) {
        if (v == null) {
            return '';
        }
        if (v instanceof Date) {
            return formatDate(v, null);
        }
        if (v instanceof Datetime) {
            return ((Datetime) v).format();
        }
        if (v instanceof Decimal) {
            return ((Decimal) v).toPlainString();
        }
        return String.valueOf(v);
    }

    private static Decimal toDecimal(Object v) {
        if (v == null) {
            return null;
        }
        if (v instanceof Decimal) {
            return (Decimal) v;
        }
        try {
            return Decimal.valueOf(String.valueOf(v).replace(',', '').trim());
        } catch (Exception e) {
            return null;
        }
    }

    // =====================================================================
    // Parameters
    // =====================================================================

    private static void putParam(Map<String, String> out, String key, String value) {
        if (String.isBlank(key) || !PARAM_NAME_PATTERN.matcher(key).matches()) {
            throw new EPDFException('Invalid parameter name "' + key + '". Use letters, numbers and underscores.');
        }
        out.put(key.toLowerCase(), value);
    }

    private static Map<String, Object> coerceParams(Map<String, String> raw) {
        Map<String, Object> out = new Map<String, Object>();
        if (raw == null) {
            return out;
        }
        for (String k : raw.keySet()) {
            out.put(k.toLowerCase(), coerce(raw.get(k)));
        }
        return out;
    }

    @TestVisible
    private static Object coerce(String v) {
        if (v == null) {
            return null;
        }
        String s = v.trim();
        if (Pattern.matches('-?\\d{1,9}', s)) {
            return Integer.valueOf(s);
        }
        if (Pattern.matches('-?\\d+\\.\\d+', s)) {
            return Decimal.valueOf(s);
        }
        if (Pattern.matches('\\d{4}-\\d{2}-\\d{2}', s)) {
            return Date.valueOf(s);
        }
        if (s.equalsIgnoreCase('true') || s.equalsIgnoreCase('false')) {
            return Boolean.valueOf(s);
        }
        return s;
    }
}
