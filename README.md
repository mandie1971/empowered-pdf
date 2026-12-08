# Empowered PDF for Salesforce

A small, portable, in-platform PDF generator. Upload a Word template, drop in merge tags, and generate PDFs that attach to the record. It can also email the PDFs in bulk from a scheduled flow, which covers use cases like year-end tax receipts, and print a whole batch of letters and mailing labels as one PDF.

There are no managed-package dependencies and nothing client-specific. Templates are records, so the same code works in NPSP, Nonprofit Cloud, or any org.

## Why the code is public

Empowered PDF didn't start out free. At first I set it up for clients myself for a one-time fee. Then I thought about selling it as a product, so I added activation keys: each org needed a key that I signed for it. Over time I realized I'd rather it just be useful to people. In version 1.3.0 (November 2026), I removed the keys and the usage limits, and Empowered PDF became free.

Free still asks you to trust a stranger's code in your org, with access to your data. Someday I'd like to list it on AppExchange, which comes with Salesforce's security review, but I haven't started that process yet. Until then, the code is here so you don't have to just trust me. You can read exactly what it does.

A few leftovers from the paid days are still in the package. The `EPDF_License__c` object and the license classes are empty and unused now. They stay because Salesforce doesn't let a package delete parts that earlier versions shipped.

**The source is published so people can check it. It isn't open source.** © 2026 Agency LLC. All rights reserved. You're welcome to read the code and to install the official package for free. You may not copy, modify, redistribute or resell the code. If you'd like to use it some other way, email me at mandie@agencyconsulting.org.

## What's in the box

| Piece                                                     | What it does                                                                                                                                                                  |
| --------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `EPDF_Template__c`                                        | Holds the template: HTML body (converted from .docx), root object, loop filters, file name, and email settings                                                                |
| `EPDF_Log__c`                                             | One row per generated or emailed document, and one row per Batch Letters batch. It also prevents duplicate sends on re-runs                                                   |
| **Empowered PDF Builder** tab (`epdfBuilder`)             | Upload a .docx, set the root object, browse and copy merge tags, preview against a real record, save                                                                          |
| `epdfGenerate`                                            | Record page component or quick action. Pick a template, preview it, then **Generate PDF** or **Generate & Email**                                                             |
| **Batch Letters** tab (`epdfBatch`) + `EPDF_Selection__c` | Saved selections of who gets a letter. Prints all their letters, or a label sheet, as one PDF, then **Mark as Sent**                                                          |
| Flow action **Empowered PDF: Generate Document**          | Bulk-safe invocable for scheduled or record-triggered flows. Runs asynchronously                                                                                              |
| `EPDF_Render` page                                        | Visualforce `renderAs="pdf"` engine                                                                                                                                           |
| `EPDF_Admin` / `EPDF_User`                                | Permission sets                                                                                                                                                               |
| `EPDF_License__c`                                         | Not used since 1.3 (it held the old activation key). Kept because earlier package versions shipped it                                                                         |
| **Example Empowered PDF Flow**                            | Example/template only, installed inactive. A scheduled flow that generates and emails year-end giving summaries. Copy it with **Save As**, then adjust and activate your copy |

## Install

1. **Install the package.** Open this link while logged in to your org (for a sandbox, change `login` to `test`):
   https://login.salesforce.com/packaging/installPackage.apexp?p0=04tfj000000qYNNAA2
   Choose **Install for Admins Only**, then give access with the permission sets below.
2. **Assign permission sets.** Give `EPDF_Admin` to whoever builds templates and `EPDF_User` to whoever generates documents. Also give `EPDF_User` to the user that runs scheduled flows (usually the Default Workflow User).
3. **Add the action.** Go to Object Manager → _Contact_ (or any object) → Buttons, Links, and Actions → New Action. Set Action Type to _Lightning Web Component_ and choose `agncy:epdfGenerate`. Add it to the page layout.
4. **For email:** check that Setup → Deliverability is set to _All email_. Optionally verify an Org-Wide Email Address and put it on the template.

## Building a template

1. Write the letter in Word and type tags where data goes, e.g. `Dear {{FirstName}},`.
2. Open the **Empowered PDF Builder** tab, choose the Root Object, and upload the .docx.
3. Use the field picker on the right to copy exact tags, paste them into Word, and re-upload.
4. Preview with a real record Id, then save.

**Tips for Word:**

- Put each loop's rows in a **table**. If `{{#each X}}` and `{{/each}}` sit in the same table row, the whole row repeats once per child record.
- Block tags (`{{#each}}`, `{{/each}}`, `{{#if}}`, `{{else}}`, `{{/if}}`) can go on their own lines. Those empty paragraphs are removed automatically.
- Images, such as a logo or a signature, are extracted and stored as Files linked to the template.
- The PDF follows the Word layout: paragraph spacing, line height, indents, alignment, tab stops, the page margins, the header (letterhead) and footer with their images, and table column widths, row heights and cell margins. Lay the document out the way you want it in Word; the converter keeps it, it doesn't reflow or "fix" it. If the PDF differs from Word, compare page counts first: Word may lay it out the same way.
- Not carried over: text boxes and other floating shapes. Put that content in a table or in the header instead.
- Fonts are replaced by the PDF engine's fonts (see **Limits and behavior**), so text can wrap slightly differently than in Word.
- If the header, footer or margins can't be read, the Builder warns you and skips them. You can add them yourself under **Custom CSS and HTML** (answer _Yes_) using **Page CSS**.

### Tag reference

| Tag                                        | Result                                                                 |
| ------------------------------------------ | ---------------------------------------------------------------------- |
| `{{FirstName}}`                            | Field on the root record                                               |
| `{{Account.Owner.Name}}`                   | Parent lookup fields (up to 5 levels)                                  |
| `{{Amount \| currency}}`                   | `$1,234.50`. Use `currency:£` to change the symbol                     |
| `{{Amount \| number:0}}`                   | `1,235`                                                                |
| `{{CloseDate \| date}}`                    | `January 5, 2025`. Use `date:MM/dd/yyyy` for any Java date pattern     |
| `{{Title \| default:Friend}}`              | Fallback text when the field is blank                                  |
| `{{Name \| upper}}` / `lower`              | Change case                                                            |
| `{{Rich_Text__c \| raw}}`                  | Insert the field's HTML without escaping                               |
| `{{#each Opportunities}} … {{/each}}`      | Repeat for each child record. Use `{{else}}` for the "no records" case |
| `{{$index}}`                               | Row number inside a loop                                               |
| `{{$root.Name}}`                           | Root record field from inside a loop                                   |
| `{{sum Opportunities.Amount \| currency}}` | Total of a child field (put it outside the loop)                       |
| `{{count Opportunities}}`                  | Number of child rows                                                   |
| `{{#if Field}} … {{else}} … {{/if}}`       | Conditional. `{{#unless}}` is the reverse                              |
| `{{$param.year}}`                          | Runtime parameter                                                      |
| `{{$today \| date}}`                       | Today's date                                                           |

Nested loops (a loop inside a loop) are not supported.

### Loops and loop filters

**What is a loop?** A loop repeats part of the template once for each related record. For example, a giving summary with one table row per gift.

Loops use the Root Object's **related lists**: the records that point _to_ this record. Examples:

| Root Object         | Related list you could loop over    |
| ------------------- | ----------------------------------- |
| Contact             | Opportunities (gifts), Cases, Tasks |
| Account / Household | Opportunities, Contacts             |
| Campaign            | Campaign Members                    |

The field picker lists them under **Related lists (loops)**, with the exact name to use in tags.

A template loops **only** if it uses one of these tags:

- `{{#each Opportunities}} … {{/each}}`: repeat a section or table row per record
- `{{sum Opportunities.Amount}}`: add up a field across the records
- `{{count Opportunities}}`: count the records

These never loop, because each is a single value:

- Fields on the record itself, like `{{FirstName}}`, including total fields like `{{npo02__OppAmountLastYear__c}}`
- Parent (lookup) fields, like `{{Account.Name}}`

So a tax receipt that prints a total field from the Account (and doesn't list each gift) has no loop and needs no loop filter.

**What is a loop filter?** By default, a loop includes **every** related record. A loop filter narrows that down.

In the Builder, the **Lists and totals (loops)** section asks two questions and only shows the filter box when you need it:

1. **Does this template list related records or show totals or counts from them?** (Totals use `{{sum}}`; counts use `{{count}}`.) Answer _No_ if it only uses fields from the record and its parents. Nothing else to set up.
2. If _Yes_: **Which related records should it include?** _All of them_ needs no filter. _Only some_ (one year, only won gifts, the 10 newest) shows the filter builder.

When you open a saved template, the answers are filled in for you: a saved filter means _Only some_, and loop tags without a filter mean _All of them_. If you switch to an answer that hides the box, the filter is cleared so it can't apply without you seeing it (switching back in the same session brings it back).

**Building a filter.** No JSON needed. The filter builder shows one card per related list:

- **Which related lists:** cards appear automatically for each related list the template uses in `{{#each}}`, `{{sum}}`, or `{{count}}`. Before uploading, choose one in **Which related list do you want to filter?** If the template has more than one list (for example, a household statement showing gifts _and_ household members), click **My template has another list to filter** to add a card for the second one. A card for a related list the template doesn't use says so, because it has no effect.
- **Conditions:** each row is **Field**, **condition**, **value**. The fields come from the related object (for Opportunities: Close Date, Amount, Stage, Won…), and the conditions fit the field type:

  | Field type        | Conditions                                                                                                                  |
  | ----------------- | --------------------------------------------------------------------------------------------------------------------------- |
  | Checkbox          | is checked, is not checked                                                                                                  |
  | Picklist          | is, is not, is any of, is none of (pick from the real values)                                                               |
  | Date              | is in the year entered when generating, is this year, is last year, is in the last N days, is on, is on or after, is before |
  | Number / currency | equals, does not equal, is greater than, is at least, is less than, is at most                                              |
  | Text              | is, is not, contains, starts with                                                                                           |

  All of them also have _is blank_ / _is not blank_. Use **Add condition** for more rows. A record must match every row (AND). For "or" within one picklist, use _is any of_.

- **Sort by** and **Show at most (rows)** are optional.
- A plain-English summary under each card describes the filter, e.g. "Includes Opportunities where Won is checked and Close Date is in the year entered when generating, sorted by Close Date (oldest first)."

**"The year entered when generating"** makes one template work for any year. Enter it as `year=2025` on the Generate Document screen, in the Builder preview's **Parameters** box, or in a flow's **Parameters**. If it's missing, generation stops with an error.

**Edit as JSON (advanced).** For anything the dropdowns can't express, such as "or" across different fields or fields on a parent record, click **Edit as JSON (advanced)** and write the filter by hand. **Back to dropdowns** switches back when the filter is simple enough to show. A saved filter that's too complex opens in the JSON box with a note. The format is:

```json
{
  "Opportunities": {
    "where": "IsWon = true AND CALENDAR_YEAR(CloseDate) = :year",
    "orderBy": "CloseDate ASC",
    "limit": 500
  }
}
```

The key is the related list name; `where` is a SOQL condition on the related record's fields; `orderBy` and `limit` are optional. Any `:name` is filled from a parameter the same way as `:year`, e.g. `:region` with `region=West`.

### Yearly totals: rollup field or loop filter?

There are two ways to put a donor's yearly total on a receipt: a total field on the record (no loop) or a loop over the gifts with a year filter. Which one gives the right number depends on **when the PDF is generated**.

**Option 1: an NPSP rollup field**, such as `{{npo02__OppAmountThisYear__c | currency}}`

"This year" and "last year" are measured from **today's date**, not from the year the receipt is for. On January 1 the numbers shift: last year's gifts move into `npo02__OppAmountLastYear__c`, and `npo02__OppAmountThisYear__c` starts again near $0.

| You generate the receipt…                                               | For gifts made in… | Use                                                                                           |
| ----------------------------------------------------------------------- | ------------------ | --------------------------------------------------------------------------------------------- |
| In December                                                             | This year          | `npo02__OppAmountThisYear__c`                                                                 |
| In January or later                                                     | Last year          | `npo02__OppAmountLastYear__c`                                                                 |
| Any time, for an older year (e.g., a donor asks for their 2023 receipt) | Any year           | A loop filter (option 2). The rollup fields only cover this year, last year and two years ago |

Also keep in mind:

- Rollup fields refresh when NPSP's nightly rollup job runs, so a gift entered today may not be counted until tomorrow.
- They count whatever your NPSP rollup settings include. Check that matches what belongs on a tax receipt (for example, in-kind gifts or certain record types).
- They give a total only. They can't list the individual gifts.

**Option 2: a loop filter with `:year`**

The template says which year it's for, and the PDF shows that year's gifts no matter when it is generated:

1. In the filter builder, add two conditions to the gifts card: **Won** _is checked_ and **Close Date** _is in the year entered when generating_.
2. In the template, use `{{sum RELATIONSHIP.Amount | currency}}` for the total and, if you want, an `{{#each RELATIONSHIP}}` table to list each gift.
3. Supply the year each time you generate: `year=2025`. The Generate Document screen shows a box for it, the Builder preview has a **Parameters** box, and a flow passes it in **Parameters** (see `fxYearParam` below). If the year is missing, generation stops with an error instead of producing a wrong receipt.

Use a rollup field when you only need a total and you generate in the same year as the gifts. Use a loop filter for anything sent in January, re-sent later, or that lists each gift.

### Emailing the PDF

The Builder's **Email** section starts with one question: **Will this PDF be emailed as an attachment?**

- **No. Just save it to the record.** Nothing to fill in. Every generated PDF is saved to the record's Files.
- **Yes. Save it to the record and email it as an attachment.** The email settings appear.

Saving email settings doesn't send anything. An email goes out only when someone checks **Email the PDF to the recipient** on the Generate Document screen (the button changes to **Generate & Email**), or a flow sets **Email to Recipient** to True. If you might ever email a template, answer _Yes_ and fill in the settings when you build it.

What you need to fill in depends on the Root Object:

| Setting           | Root Object is Contact, Lead or User                                                                                                                                            | Any other Root Object (Account, Opportunity, Campaign…)                                                                                                            |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Send To**       | Optional. Defaults to the record itself                                                                                                                                         | **Required.** Pick the lookup to the Contact who should receive it, e.g. `npe01__One2OneContact__c` on a Household Account. Choose **Other** to type a longer path |
| **Send From**     | Optional. Pick a verified org-wide address (Setup → Organization-Wide Addresses), or leave it as the user who generates it. In a scheduled flow, that's the flow's running user | Same                                                                                                                                                               |
| **Email Subject** | Recommended. Merge tags work. Blank uses the template name                                                                                                                      | Same                                                                                                                                                               |
| **Email Body**    | Recommended. HTML and merge tags work. Blank sends "Please find your document attached."                                                                                        | Same                                                                                                                                                               |

Contacts with no email address or with **Email Opt Out** checked are skipped. Their PDF is still saved, and the log says why.

### Moving templates between orgs (export and import)

Use **Import / Export** at the top right of the Builder to copy templates from a sandbox to production, between client orgs, or into a new version of Empowered PDF.

- **Export this template** downloads the template on screen as a `.epdf.json` file.
- **Export all templates** downloads every template in one file.
- **Import from file** reads an export file:
  - **One template:** it opens in the Builder, not saved yet, so you can review it and click **Save Template**.
  - **Several templates:** you're asked to confirm, then they're all saved.

  Either way, a template with the same name as one already in the org replaces it. Flows find templates by name, so they keep working.

The file includes every setting and the images from the Word document, so images show up in the new org. It doesn't include the original .docx or the logs. Fields are stored by their Builder names, not Salesforce API names, so a file also imports into a namespaced version of the package.

## Batch Letters (printed letters and labels)

The **Batch Letters** tab is for letters that go out by mail. Instead of one PDF per record, it prints every letter in a batch as **one PDF**, ready for the printer, plus an optional sheet of mailing labels.

### Saved selections

An admin clicks **New Saved Selection** and fills in:

| Setting                           | What it means                                                                                                                                                                     |
| --------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Name**                          | e.g. _Letter Requested_                                                                                                                                                           |
| **Object**                        | The records that get letters, usually Contact                                                                                                                                     |
| **Who gets a letter**             | A filter on that object, built with the same dropdowns as loop filters (e.g. _Letter Requested is checked_)                                                                       |
| **Letter template**               | An Empowered PDF template with that object as its Root Object                                                                                                                     |
| **Label template**                | Optional. A Word label sheet made with **Mailings → Labels**, with merge tags in each label and Word's «Next Record» between labels. Labels left over on the last sheet are blank |
| **Clear this field**              | Optional. Emptied (or unchecked) by **Mark as Sent**, usually the field that requested the letter, so the next batch starts empty                                                 |
| **Set this date field to today**  | Optional. Set by **Mark as Sent**, e.g. _Last Letter Sent_                                                                                                                        |
| **Save a copy of each letter on** | Optional. Also saves each letter as its own PDF in Files, on the record itself or on a related record (e.g. a tax receipt on the donor's Account). Needs a letter template        |

### Printing a batch

1. Pick a saved selection. The screen shows how many records match right now (up to 500 per batch).
2. Click **Print Letters** (and **Print Labels** if the selection has a label template). This creates a **batch**: an Empowered PDF Log that freezes the matching records in print order. The PDF opens in a new tab, and the letters and labels are saved to the batch Log.
3. Mail the letters, then click **Mark as Sent**. Only records that were printed **and still match** the filter are updated, so a request that changed after printing is left alone. If the selection has no field to clear or date to set, the batch is marked sent as soon as it prints.

**Recent batches** lists earlier batches. **Print again** re-renders a batch from the current template and data, and also updates the saved letter copies.

## Example: year-end giving summary

**Template settings**

- **Name:** `Year-End Giving Summary`
- **Root Object:** `Contact`
- **File Name Pattern:** `Year-End Giving Summary {{$param.year}} - {{LastName}}`
- **Loop Config:** as above, but use the Contact → Opportunity relationship that your org's gifts actually use. Check the field picker. NPSP gifts are usually linked through **Primary Contact**, not the standard `Opportunities` relationship.
- **Email Subject:** `Your {{$param.year}} giving summary`
- **Email Body:** `<p>Dear {{FirstName}},</p><p>Thank you for your support in {{$param.year}}. Your year-end giving summary is attached for your tax records.</p>`

**Letter skeleton for Word**

> {{$today | date}}
>
> {{FirstName}} {{LastName}}<br>{{MailingStreet}}<br>{{MailingCity}}, {{MailingState}} {{MailingPostalCode}}
>
> Dear {{FirstName}},
>
> Thank you for your generous support in {{$param.year}}…
>
> | Date                                                   | Amount                          |
> | ------------------------------------------------------ | ------------------------------- |
> | {{#each RELATIONSHIP}}{{CloseDate \| date:MM/dd/yyyy}} | {{Amount \| currency}}{{/each}} |
>
> **Total {{$param.year}} giving: {{sum RELATIONSHIP.Amount | currency}}**
>
> No goods or services were provided in exchange for these contributions. _(Confirm the exact wording with your tax advisor.)_

### Scheduled flow

The package includes **Example Empowered PDF Flow** (`Example_Empowered_PDF_Flow`), a working example of this flow. It is installed **inactive** and is meant as a template:

1. Open it in Flow Builder and click **Save As** → _A New Flow_.
2. In your copy, set the template name, Start conditions, and schedule.
3. Activate your copy. Leave the example inactive.

The example finds last year's gifts with a Get Records element (`Opportunity.ContactId`, won, closed last year), so it works without NPSP. In NPSP, replace **Get Gifts** and **Gave Last Year?** with the Start condition below.

To build it by hand instead, use these element descriptions.

**Flow:** Scheduled-Triggered Flow

- **Label:** `Empowered PDF - Year-End Giving Summaries`
- **Description:** `Runs once in January. Generates last year's giving summary PDF for each donor contact, saves it to the contact's Files and emails it. Safe to re-run: contacts already emailed for the same year are skipped (see Empowered PDF Logs).`

**Start**

- **Schedule:** Once, mid-January, or Yearly.
- **Object:** Contact
- **Conditions:** `Email` Is Null = False, `HasOptedOutOfEmail` = False, and in NPSP `npo02__OppAmountLastYear__c` Greater Than 0.
- **Description:** `Donor contacts with an email address who gave last year.`

**Formula resource** `fxYearParam` (Text): `"year=" & TEXT(YEAR({!$Flow.CurrentDate}) - 1)`

- **Description:** `Builds the Empowered PDF parameter for the previous calendar year, e.g. year=2025.`

**Action:** _Empowered PDF: Generate Document_

- **Label:** `Generate and Email Giving Summary`
- **Description:** `Queues the Year-End Giving Summary PDF for this contact, attaches it to Files and emails it. Skips contacts already emailed for this year.`
- **Template Name or Id:** `Year-End Giving Summary`
- **Record Id:** `{!$Record.Id}`
- **Parameters:** `{!fxYearParam}`
- **Email to Recipient:** `{!$GlobalConstant.True}`
- **Skip If Already Done:** `{!$GlobalConstant.True}`

Track the results in a **Empowered PDF Logs** list view or report, grouped by Status.

## Free to use

Empowered PDF is free, with no activation key and no limits on PDFs or templates. Version 1.3 removed the activation keys and free-version limits from 1.0 and 1.1. Orgs that already have a key keep working the same way.

The Home page's welcome card ends with a line offering help with setup or templates, with an email link.

## Limits and behavior

- **Email:** Apex can send about 5,000 external emails per org per day. If the limit is hit, the PDF is still saved and the log is marked _Failed_ with a "run again tomorrow" note. Re-running sends only what's left, and it reuses the saved PDFs.
- **Throughput:** each queued job handles 20 documents, then chains the next job.
- **Security:** queries run in user mode, so the running user needs access to the records and fields in the template. Loop filters are written by template admins, so keep `EPDF_Admin` limited.
- **Fonts:** the Visualforce PDF engine supports Arial Unicode MS, Helvetica, Times, and Courier. The default is Helvetica, which has bold and italic. Arial Unicode MS has no bold or italic; set it in Page CSS only if you need non-Latin characters.
- **Page footer:** add this to Page CSS:
  `@page { @bottom-center { content: "Page " counter(page) " of " counter(pages); font-size: 9pt; } }`
- **Images in the PDF:** these are served from Files linked to the template. If a logo doesn't render in the PDF, upload it as a static resource and reference `/resource/YourLogo` in the template HTML.

## File map

```
force-app/main/default
├── flows/Example_Empowered_PDF_Flow   example scheduled flow (inactive template)
├── classes
│   ├── EPDF_MergeService.cls   merge engine (parser, query planner, formatters)
│   ├── EPDF_Service.cls        PDF rendering + file creation
│   ├── EPDF_RenderController.cls  Visualforce controller
│   ├── EPDF_Invocable.cls      Flow action, duplicate protection
│   ├── EPDF_Queueable.cls      async render → attach → email
│   ├── EPDF_Controller.cls     LWC API
│   ├── EPDF_BatchService.cls   Batch Letters: selections, batches, Mark as Sent, saved letter copies
│   ├── EPDF_BatchController.cls  Batch Letters LWC API + printing
│   ├── EPDF_Tests.cls
│   └── EPDF_BatchTests.cls
├── lwc
│   ├── epdfBuilder    builder tab (docxStyles.js: Word layout; templateTransfer.js: export/import file format)
│   ├── epdfBatch      Batch Letters tab
│   ├── epdfHome       app home page (welcome card with an email link)
│   ├── epdfLoopFilter loop filter builder
│   ├── epdfFieldPicker        merge tag browser
│   └── epdfGenerate           record page / quick action
├── objects                      EPDF_Template__c, EPDF_Log__c, EPDF_Selection__c, EPDF_License__c (unused since 1.3)
├── pages/EPDF_Render.page
├── permissionsets               EPDF_Admin, EPDF_User
├── staticresources/mammoth.js   mammoth.browser.min.js 1.8.0 (BSD-2-Clause)
└── tabs, layouts
```

## Third-party software

The builder uses [mammoth.js](https://github.com/mwilliamson/mammoth.js) (BSD 2-Clause). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
