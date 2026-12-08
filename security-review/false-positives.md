# Empowered PDF: Code Analyzer false positives

Notes on Code Analyzer's security findings, written ahead of a future AppExchange security review.

Scan: `sf code-analyzer run --rule-selector Recommended:Security --rule-selector AppExchange`
Package: Empowered PDF (namespace `agncy`), managed 2GP.

The scan reports three findings. Each one is explained below. A note on dynamic SOQL follows, because people often ask about it even though the scan no longer flags it.

---

## 1. ProtectSensitiveData: `EPDF_Log__c.Run_Key__c`

**Finding:** "Run_Key__c is a potential auth token in a custom object."

**Why this is a false positive:** The rule matches the word "Key" in the field name. `Run_Key__c` is not a credential, token, or secret. It holds a SHA-256 hash of the template Id, record Id, run parameters and the email flag. It is used only as a unique external Id, so the same document is not generated or emailed twice (an upsert on this field).

- It grants no access to anything and cannot be used to sign in or call an API.
- It is calculated from values that are already stored on the same log record.
- It is never sent outside the org.

The field API name cannot be changed because it is part of a released managed package.

---

## 2. VfUnescapeEl: `EPDF_Render.page` lines 6 and 9

**Finding:** "Avoid unescaped user controlled content in EL" on `{!css}` and `{!html}`, which use `escape="false"`.

**Why this is a false positive:** This page renders a merged document template as a PDF (`renderAs="pdf"`). `{!html}` _is_ the document markup, so it must be output as HTML. Escaping it would print the tags as text. The content is controlled as follows:

- **Template HTML** (`EPDF_Template__c.Body__c`) is written only by admins (users with edit access to Empowered PDF Templates, granted by the `EPDF_Admin` permission set).
- **Record field values** merged into the template are HTML-escaped (`String.escapeHtml4()` in `EPDF_MergeService.renderNodes`). The only exception is when the template author explicitly marks a field `|raw`, for example to show a rich text field.
- **Run parameters** (`$param.x`, which can come from the page URL or a flow) are **always** HTML-escaped, even when marked `|raw`, so a crafted URL cannot inject markup.
- **Page CSS** (`{!css}`) is built by `EPDF_MergeService.buildCss` from fixed rules plus the admin-written `Page_CSS__c`. Saving a template is rejected if Page CSS contains `</style`, and every `<` in Page CSS is replaced with the CSS escape `\3C` when the page is built. CSS therefore can never close the `<style>` tag.
- **Error messages** shown on the page are escaped with `escapeHtml4()`.
- The page is always delivered as a PDF. The Visualforce PDF engine does not run JavaScript.
- `EPDF_RenderController` is `with sharing`, and its template and record queries run in `USER_MODE`, so a user can only render records and fields they can read.

---

## 3. Note: dynamic SOQL for filters (no longer flagged)

Saved Selections (`EPDF_Selection__c.Filter__c`) and template loop filters (`EPDF_Template__c.Loop_Config__c`) store a filter that users build with dropdowns in the filter builder. The filter text is **never pasted into a query**. `EPDF_FilterSql` processes it first:

1. It splits the filter on top-level `AND` and accepts only the condition shapes the filter builder writes (`Field = value`, `Field IN (...)`, `Field LIKE 'x%'`, `Field = null`, `Field = THIS_YEAR`, `Field = LAST_N_DAYS:n`, `CALENDAR_YEAR(Field) = :param`, and so on). Anything else, including `OR`, subqueries, functions, relationship paths and semicolons, is rejected with an error.
2. It checks that every field exists on the object and that the running user can read and filter on it (`isAccessible()`, `isFilterable()`). It also checks that the operator suits the field type.
3. It rebuilds the condition from the field's real API name (from describe), an operator from a fixed list, and **bind variables** for the values. `LIKE` values have `%`, `_` and `\` escaped. The only literals written into the query are fixed keywords (`true`, `false`, `null`, `THIS_YEAR`, `LAST_YEAR`) and the whole number in `LAST_N_DAYS:n`. One exception: multi-select `INCLUDES` values must be literals, so they are escaped (backslash, then single quote).
4. `ORDER BY` is rebuilt the same way: only sortable, readable fields plus `ASC`/`DESC`/`NULLS FIRST|LAST`.
5. The queries run with `Database.queryWithBinds(..., AccessLevel.USER_MODE)`.

Tests: `EPDF_FilterSqlTests` covers every accepted shape and many rejected injection attempts.

---

## 4. Note: one query runs in system mode on purpose

`EPDF_Invocable.process` looks up earlier runs in `EPDF_Log__c` by `Run_Key__c` using `WITH SYSTEM_MODE`. This is package bookkeeping: a duplicate check on the package's own log object. It is a safety net: if a flow ever calls this action as a background user who has no Empowered PDF permission set, the duplicate check still works. The rows it reads are never returned to the user. Only the Log Id and status of the user's own request go back to the flow.

---

## Other changes made in 1.4.0

- All SOQL and DML flagged for CRUD/FLS now run in user mode (`WITH USER_MODE` / `AccessLevel.USER_MODE`).
- Lightning components no longer use `innerHTML`. Preview HTML is parsed with `DOMParser` into an inert document. Scripts, frames, forms, `on*` event attributes and `javascript:`/`data:` URLs are removed, and the clean nodes are appended (`c/epdfSafeHtml`).
