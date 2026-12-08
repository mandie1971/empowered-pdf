/**
 * EPDF_FilterSql
 * Checks the WHERE and ORDER BY text of a filter (Saved Selections and template loop filters)
 * and rebuilds it safely before it goes into a query.
 *
 * Only the shapes the filter builder (lwc/epdfLoopFilter/filterSoql.js) writes are accepted:
 * conditions joined by AND, each one "Field operator value". Every field must exist on the object
 * and be readable and filterable by the running user. The rebuilt clause uses the field's real
 * API name, an operator from a fixed list, and bind variables for the values, so nothing the user
 * typed is pasted into the query text. The queries also run in USER_MODE.
 */
public with sharing class EPDF_FilterSql {
  /** Bind names this class makes start with this; parameters may not use it. */
  public static final String BIND_PREFIX = 'epdfF';
  /** "agncy__" in the managed package, "" when deployed without a namespace. */
  private static final String NAMESPACE_PREFIX = EPDF_Template__c.SObjectType.getDescribe()
    .getName()
    .removeEnd('EPDF_Template__c');

  public class Result {
    /** The rebuilt condition, e.g. "Status__c = :epdfF0_0 AND CreatedDate = THIS_YEAR". */
    public String soql;
    /** Parameters the filter refers to (":year"), as written. The caller binds their values. */
    public Set<String> paramNames = new Set<String>();
  }

  private static final Set<String> NUMERIC = new Set<String>{
    'CURRENCY',
    'DOUBLE',
    'INTEGER',
    'PERCENT',
    'LONG'
  };
  private static final Set<String> TEXT = new Set<String>{
    'STRING',
    'EMAIL',
    'PHONE',
    'URL',
    'TEXTAREA',
    'COMBOBOX'
  };
  private static final Set<String> COMPARE_OPS = new Set<String>{
    '=',
    '!=',
    '>',
    '>=',
    '<',
    '<='
  };

  private static final String FIELD = '([A-Za-z][A-Za-z0-9_]*)';
  private static final String PARAM = ':\\s*([A-Za-z_][A-Za-z0-9_]*)';
  private static final String QUOTED = '\'((?:[^\'\\\\]|\\\\.)*)\'';
  private static final Pattern P_YEAR_PARAM = Pattern.compile(
    '(?i)CALENDAR_YEAR\\(\\s*' + FIELD + '\\s*\\)\\s*=\\s*' + PARAM
  );
  private static final Pattern P_BOOL = Pattern.compile(
    '(?i)' + FIELD + '\\s*=\\s*(true|false)'
  );
  private static final Pattern P_NULL = Pattern.compile(
    '(?i)' + FIELD + '\\s*(=|!=)\\s*null'
  );
  private static final Pattern P_YEAR_LITERAL = Pattern.compile(
    '(?i)' + FIELD + '\\s*=\\s*(THIS_YEAR|LAST_YEAR)'
  );
  private static final Pattern P_LAST_N_DAYS = Pattern.compile(
    '(?i)' + FIELD + '\\s*=\\s*LAST_N_DAYS:(\\d{1,5})'
  );
  private static final Pattern P_LIST = Pattern.compile(
    '(?is)' + FIELD + '\\s+(NOT\\s+IN|IN|INCLUDES)\\s*\\((.*)\\)'
  );
  private static final Pattern P_LIST_ITEM = Pattern.compile(
    '(?s)\\s*' + QUOTED + '\\s*(,)?'
  );
  private static final Pattern P_LIKE = Pattern.compile(
    '(?is)' + FIELD + '\\s+LIKE\\s+' + QUOTED
  );
  private static final Pattern P_PARAM_COMPARE = Pattern.compile(
    '(?i)' + FIELD + '\\s*(!=|>=|<=|=|>|<)\\s*' + PARAM
  );
  private static final Pattern P_COMPARE = Pattern.compile(
    '(?s)' + FIELD + '\\s*(!=|>=|<=|=|>|<)\\s*(.+)'
  );
  private static final Pattern P_NUMBER = Pattern.compile(
    '-?\\d{1,18}(\\.\\d{1,18})?'
  );
  private static final Pattern P_DATE = Pattern.compile(
    '(\\d{4})-(\\d{2})-(\\d{2})'
  );
  private static final Pattern P_DATETIME = Pattern.compile(
    '(?i)(\\d{4})-(\\d{2})-(\\d{2})T00:00:00Z'
  );
  private static final Pattern P_QUOTED = Pattern.compile('(?s)' + QUOTED);
  private static final Pattern P_ORDER_ITEM = Pattern.compile(
    '(?i)\\s*' + FIELD + '(?:\\s+(ASC|DESC))?(?:\\s+NULLS\\s+(FIRST|LAST))?\\s*'
  );

  /**
   * Checks whereText and returns it rebuilt with bind variables (added to binds, named bindPrefix + n).
   * allowParams: whether ":name" parameters may be used (template loops: yes; Saved Selections: no).
   * label: what the filter belongs to, for error messages.
   */
  public static Result build(
    Schema.SObjectType type,
    String whereText,
    String bindPrefix,
    Map<String, Object> binds,
    Boolean allowParams,
    String label
  ) {
    Result r = new Result();
    if (String.isBlank(whereText)) {
      r.soql = '';
      return r;
    }
    Map<String, Schema.SObjectField> fields = type.getDescribe()
      .fields.getMap();
    List<String> out = new List<String>();
    for (String clause : splitAnd(whereText)) {
      String c = stripOuterParens(clause);
      String rebuilt = rebuildClause(
        c,
        fields,
        bindPrefix + '_' + out.size(),
        binds,
        r,
        allowParams
      );
      if (rebuilt == null) {
        throw new EPDF_MergeService.EPDFException(
          'The ' +
            label +
            ' filter has a condition Empowered PDF cannot use: "' +
            clause.abbreviate(200) +
            '". Rebuild it with the filter builder.'
        );
      }
      out.add(rebuilt);
    }
    for (String name : r.paramNames) {
      if (name.toLowerCase().startsWith(BIND_PREFIX.toLowerCase())) {
        throw new EPDF_MergeService.EPDFException(
          'Parameter names may not start with "' + BIND_PREFIX + '".'
        );
      }
    }
    r.soql = String.join(out, ' AND ');
    return r;
  }

  /** Checks an ORDER BY list ("Field ASC, Other DESC NULLS LAST") and returns it with real field names. */
  public static String orderBy(
    Schema.SObjectType type,
    String orderByText,
    String label
  ) {
    Map<String, Schema.SObjectField> fields = type.getDescribe()
      .fields.getMap();
    List<String> out = new List<String>();
    for (String item : orderByText.split(',')) {
      Matcher m = P_ORDER_ITEM.matcher(item);
      Schema.DescribeFieldResult d = m.matches()
        ? describe(fields, m.group(1))
        : null;
      if (d == null || !d.isSortable()) {
        throw new EPDF_MergeService.EPDFException(
          'Invalid sort order for ' + label + ': ' + orderByText.abbreviate(200)
        );
      }
      String s = d.getName();
      if (m.group(2) != null) {
        s += ' ' + m.group(2).toUpperCase();
      }
      if (m.group(3) != null) {
        s += ' NULLS ' + m.group(3).toUpperCase();
      }
      out.add(s);
    }
    return String.join(out, ', ');
  }

  // ------------------------------------------------------------------ clauses

  private static String rebuildClause(
    String c,
    Map<String, Schema.SObjectField> fields,
    String bind,
    Map<String, Object> binds,
    Result r,
    Boolean allowParams
  ) {
    Matcher m;
    Schema.DescribeFieldResult d;

    m = P_YEAR_PARAM.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      if (!allowParams || !isCategory(d, 'date', 'datetime')) {
        return null;
      }
      r.paramNames.add(m.group(2));
      return 'CALENDAR_YEAR(' + d.getName() + ') = :' + m.group(2);
    }
    m = P_BOOL.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      return isCategory(d, 'bool', null)
        ? d.getName() + ' = ' + m.group(2).toLowerCase()
        : null;
    }
    m = P_NULL.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      return d != null &&
        category(d) != 'bool'
        ? d.getName() + ' ' + m.group(2) + ' null'
        : null;
    }
    m = P_YEAR_LITERAL.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      return isCategory(d, 'date', 'datetime')
        ? d.getName() + ' = ' + m.group(2).toUpperCase()
        : null;
    }
    m = P_LAST_N_DAYS.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      return isCategory(d, 'date', 'datetime')
        ? d.getName() + ' = LAST_N_DAYS:' + Integer.valueOf(m.group(2))
        : null;
    }
    m = P_LIST.matcher(c);
    if (m.matches()) {
      return listClause(
        describe(fields, m.group(1)),
        m.group(2).toUpperCase().normalizeSpace(),
        m.group(3),
        bind,
        binds
      );
    }
    m = P_LIKE.matcher(c);
    if (m.matches()) {
      return likeClause(describe(fields, m.group(1)), m.group(2), bind, binds);
    }
    m = P_PARAM_COMPARE.matcher(c);
    if (m.matches()) {
      d = describe(fields, m.group(1));
      if (
        !allowParams ||
        d == null ||
        category(d) == 'bool' ||
        category(d) == 'multi'
      ) {
        return null;
      }
      r.paramNames.add(m.group(3));
      return d.getName() + ' ' + m.group(2) + ' :' + m.group(3);
    }
    m = P_COMPARE.matcher(c);
    if (m.matches()) {
      return compareClause(
        describe(fields, m.group(1)),
        m.group(2),
        m.group(3).trim(),
        bind,
        binds
      );
    }
    return null;
  }

  /** IN / NOT IN on a picklist, INCLUDES on a multi-select picklist. */
  private static String listClause(
    Schema.DescribeFieldResult d,
    String keyword,
    String listText,
    String bind,
    Map<String, Object> binds
  ) {
    List<String> values = parseList(listText);
    if (d == null || values == null) {
      return null;
    }
    String cat = category(d);
    if (keyword == 'INCLUDES') {
      if (cat != 'multi') {
        return null;
      }
      // INCLUDES needs literals, so each value is escaped (backslash first, then quote).
      List<String> quoted = new List<String>();
      for (String v : values) {
        quoted.add('\'' + v.replace('\\', '\\\\').replace('\'', '\\\'') + '\'');
      }
      return d.getName() + ' INCLUDES (' + String.join(quoted, ', ') + ')';
    }
    if (cat != 'pick') {
      return null;
    }
    binds.put(bind, values);
    return d.getName() + (keyword == 'IN' ? ' IN :' : ' NOT IN :') + bind;
  }

  /** "contains" ('%x%') and "starts with" ('x%') on a text field. */
  private static String likeClause(
    Schema.DescribeFieldResult d,
    String raw,
    String bind,
    Map<String, Object> binds
  ) {
    if (
      !isCategory(d, 'text', null) ||
      raw.length() < 2 ||
      !raw.endsWith('%') ||
      raw.endsWith('\\%')
    ) {
      return null;
    }
    Boolean contains = raw.startsWith('%');
    String core = contains
      ? raw.substring(1, raw.length() - 1)
      : raw.substring(0, raw.length() - 1);
    if (
      String.isEmpty(core) ||
      Pattern.compile('(^|[^\\\\])[%_]').matcher(core).find()
    ) {
      return null;
    }
    String plain = unescape(core);
    String pattern = plain.replace('\\', '\\\\')
      .replace('%', '\\%')
      .replace('_', '\\_');
    binds.put(bind, contains ? '%' + pattern + '%' : pattern + '%');
    return d.getName() + ' LIKE :' + bind;
  }

  /** Field = value, Field > value, and so on. */
  private static String compareClause(
    Schema.DescribeFieldResult d,
    String op,
    String lit,
    String bind,
    Map<String, Object> binds
  ) {
    if (d == null || !COMPARE_OPS.contains(op)) {
      return null;
    }
    String cat = category(d);
    Object value = null;
    if (cat == 'num') {
      if (!P_NUMBER.matcher(lit).matches()) {
        return null;
      }
      value = Decimal.valueOf(lit);
    } else if (cat == 'date') {
      Matcher m = P_DATE.matcher(lit);
      if (!m.matches() || !(op == '=' || op == '>=' || op == '<')) {
        return null;
      }
      value = Date.newInstance(
        Integer.valueOf(m.group(1)),
        Integer.valueOf(m.group(2)),
        Integer.valueOf(m.group(3))
      );
    } else if (cat == 'datetime') {
      Matcher m = P_DATETIME.matcher(lit);
      if (!m.matches() || !(op == '>=' || op == '<')) {
        return null;
      }
      value = Datetime.newInstanceGmt(
        Integer.valueOf(m.group(1)),
        Integer.valueOf(m.group(2)),
        Integer.valueOf(m.group(3))
      );
    } else if (cat == 'pick' || cat == 'text' || cat == 'ref') {
      Matcher m = P_QUOTED.matcher(lit);
      if (!m.matches() || !(op == '=' || (op == '!=' && cat != 'ref'))) {
        return null;
      }
      value = unescape(m.group(1));
    } else {
      return null;
    }
    binds.put(bind, value);
    return d.getName() + ' ' + op + ' :' + bind;
  }

  // ------------------------------------------------------------------ helpers

  private static Schema.DescribeFieldResult describe(
    Map<String, Schema.SObjectField> fields,
    String name
  ) {
    Schema.SObjectField f = fields.get(name.toLowerCase());
    if (
      f == null &&
      String.isNotBlank(NAMESPACE_PREFIX) &&
      name.toLowerCase().endsWith('__c') &&
      name.countMatches('__') == 1
    ) {
      // In the managed package, the map keys of the package's own fields carry the namespace.
      f = fields.get((NAMESPACE_PREFIX + name).toLowerCase());
    }
    if (f == null) {
      return null;
    }
    Schema.DescribeFieldResult d = f.getDescribe();
    return d.isAccessible() && d.isFilterable() ? d : null;
  }

  private static Boolean isCategory(
    Schema.DescribeFieldResult d,
    String a,
    String b
  ) {
    if (d == null) {
      return false;
    }
    String cat = category(d);
    return cat == a || (b != null && cat == b);
  }

  /** Same groups as categoryOf() in filterSoql.js. */
  private static String category(Schema.DescribeFieldResult d) {
    String t = String.valueOf(d.getType()).toUpperCase();
    if (t == 'BOOLEAN') {
      return 'bool';
    } else if (t == 'PICKLIST') {
      return 'pick';
    } else if (t == 'MULTIPICKLIST') {
      return 'multi';
    } else if (t == 'DATE') {
      return 'date';
    } else if (t == 'DATETIME') {
      return 'datetime';
    } else if (NUMERIC.contains(t)) {
      return 'num';
    } else if (TEXT.contains(t)) {
      return 'text';
    } else if (t == 'REFERENCE' || t == 'ID') {
      return 'ref';
    }
    return null;
  }

  /** Splits on top-level AND, ignoring ANDs inside quotes or parentheses (same as splitAnd in filterSoql.js). */
  @TestVisible
  private static List<String> splitAnd(String s) {
    List<String> parts = new List<String>();
    Integer depth = 0;
    Boolean inQuote = false;
    Integer start = 0;
    Integer n = s.length();
    Pattern andWord = Pattern.compile('(?i)^\\s+AND\\s+');
    for (Integer i = 0; i < n; i++) {
      String ch = s.substring(i, i + 1);
      if (inQuote) {
        if (ch == '\\') {
          i++;
        } else if (ch == '\'') {
          inQuote = false;
        }
        continue;
      }
      if (ch == '\'') {
        inQuote = true;
      } else if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
      } else if (depth == 0 && ch.isWhitespace()) {
        Matcher m = andWord.matcher(s.substring(i));
        if (m.find()) {
          parts.add(s.substring(start, i).trim());
          i += m.end() - 1;
          start = i + 1;
        }
      }
    }
    parts.add(s.substring(start).trim());
    List<String> out = new List<String>();
    for (String p : parts) {
      if (p.length() > 0) {
        out.add(p);
      }
    }
    return out;
  }

  private static String stripOuterParens(String clause) {
    String c = clause.trim();
    if (c.startsWith('(') && c.endsWith(')')) {
      c = c.substring(1, c.length() - 1).trim();
    }
    return c;
  }

  /** Parses "'a', 'b', 'c'"; null unless the whole text is a list of quoted values. */
  private static List<String> parseList(String listText) {
    List<String> out = new List<String>();
    Matcher m = P_LIST_ITEM.matcher(listText);
    Integer used = 0;
    Integer n = listText.length();
    while (used < n) {
      m.region(used, n);
      if (!m.lookingAt()) {
        return null;
      }
      out.add(unescape(m.group(1)));
      used = m.end();
      if (m.group(2) == null) {
        break;
      }
    }
    return used == n && !out.isEmpty() ? out : null;
  }

  /** Turns \x back into x (the builder escapes \ and ' this way). */
  private static String unescape(String s) {
    return s.replaceAll('\\\\(.)', '$1');
  }
}
