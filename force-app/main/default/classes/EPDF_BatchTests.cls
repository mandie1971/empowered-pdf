@IsTest
private class EPDF_BatchTests {
  private static final String LABEL_BODY =
    '<table><tr><td><p>{{FirstName}} {{LastName}}</p><img src="x.png"/></td><td></td>' +
    '<td><p><strong>&laquo;Next Record&raquo;</strong>{{FirstName}} {{LastName}}</p></td></tr></table><p style="margin:0"></p>';

  @TestSetup
  static void setup() {
    insert new List<Contact>{
      new Contact(FirstName = 'Ann', LastName = 'Able', Title = 'LETTER'),
      new Contact(FirstName = 'Bob', LastName = 'Baker', Title = 'LETTER'),
      new Contact(FirstName = 'Cy', LastName = 'Cole', Title = 'LETTER'),
      new Contact(FirstName = 'Dee', LastName = 'Dunn', Title = 'Other')
    };
    insert new List<EPDF_Template__c>{
      new EPDF_Template__c(
        Name = 'Batch Letter',
        Root_Object__c = 'Contact',
        Active__c = true,
        Body__c = '<p>Dear {{FirstName}},</p>'
      ),
      new EPDF_Template__c(
        Name = 'Batch Labels',
        Root_Object__c = 'Contact',
        Active__c = true,
        Body__c = LABEL_BODY
      )
    };
  }

  private static Id templateId(String name) {
    return [SELECT Id FROM EPDF_Template__c WHERE Name = :name].Id;
  }

  private static String selectionJson(Id id) {
    EPDF_BatchController.SelectionDto d = new EPDF_BatchController.SelectionDto();
    d.id = id;
    d.name = 'Letter Requested';
    d.objectApiName = 'contact';
    d.filter = '{"Contact": {"where": "Title = \'LETTER\'", "orderBy": "LastName ASC"}}';
    d.letterTemplateId = templateId('Batch Letter');
    d.labelTemplateId = templateId('Batch Labels');
    d.clearField = 'title';
    d.dateField = 'birthdate';
    return System.JSON.serialize(d);
  }

  private static User admin() {
    Profile p = [
      SELECT Id
      FROM Profile
      WHERE Name = 'System Administrator'
      LIMIT 1
    ];
    String key = String.valueOf(Crypto.getRandomInteger()).replace('-', '');
    User u = new User(
      ProfileId = p.Id,
      LastName = 'EpdfBatch',
      Alias = 'epdfbat',
      Email = 'epdf.batch@example.com',
      Username = 'epdf.batch.' + key + '@example.com',
      TimeZoneSidKey = 'America/Los_Angeles',
      LocaleSidKey = 'en_US',
      EmailEncodingKey = 'UTF-8',
      LanguageLocaleKey = 'en_US'
    );
    insert u;
    insert new PermissionSetAssignment(
      AssigneeId = u.Id,
      PermissionSetId = [
        SELECT Id
        FROM PermissionSet
        WHERE Name = 'EPDF_Admin'
        LIMIT 1
      ]
      .Id
    );
    return u;
  }

  @IsTest
  static void wordNextRecordMakesALabelTemplate() {
    System.runAs(admin()) {
      EPDF_Template__c labels = EPDF_MergeService.loadTemplate('Batch Labels');
      Assert.isTrue(EPDF_MergeService.isLabelTemplate(labels));
      Assert.isFalse(
        EPDF_MergeService.isLabelTemplate(
          EPDF_MergeService.loadTemplate('Batch Letter')
        )
      );
      EPDF_MergeService.validate(labels);
    }
  }

  @IsTest
  static void combinedLettersOnePerPageInOrder() {
    System.runAs(admin()) {
      List<Id> ids = new List<Id>();
      for (Contact c : [
        SELECT Id
        FROM Contact
        WHERE Title = 'LETTER'
        ORDER BY LastName DESC
      ]) {
        ids.add(c.Id);
      }
      String html = EPDF_MergeService.renderCombined(
        EPDF_MergeService.loadTemplate('Batch Letter'),
        ids
      );
      Assert.areEqual(3, html.countMatches('class="epdf-doc"'), html);
      Assert.areEqual(2, html.countMatches('page-break-before'), html);
      Assert.isTrue(
        html.indexOf('Cy') < html.indexOf('Bob') &&
          html.indexOf('Bob') < html.indexOf('Ann'),
        'keeps the given order: ' + html
      );
    }
  }

  @IsTest
  static void labelSheetFillsSlotsAndBlanksTheRest() {
    System.runAs(admin()) {
      List<Id> ids = new List<Id>();
      for (Contact c : [
        SELECT Id
        FROM Contact
        WHERE Title = 'LETTER'
        ORDER BY LastName
      ]) {
        ids.add(c.Id);
      }
      String html = EPDF_MergeService.renderCombined(
        EPDF_MergeService.loadTemplate('Batch Labels'),
        ids
      );
      // 2 labels per sheet, 3 records -> 2 sheets; the 4th label is empty but keeps its cell.
      Assert.areEqual(2, html.countMatches('class="epdf-doc"'), html);
      Assert.isTrue(
        html.contains('Ann Able') &&
          html.contains('Bob Baker') &&
          html.contains('Cy Cole'),
        html
      );
      Assert.areEqual(2, html.countMatches('<table>'), html);
      Assert.areEqual(
        2,
        html.countMatches('</table>'),
        'the blank label keeps the table closed: ' + html
      );
      Integer secondSheet = html.lastIndexOf('class="epdf-doc"');
      Assert.isTrue(
        html.indexOf('Cy Cole') > secondSheet,
        'third record starts the second sheet: ' + html
      );
      Assert.isFalse(html.contains('Next Record'), html);
      Assert.isFalse(
        html.contains('<p style="margin:0"></p>'),
        'trailing empty paragraph would add a blank page: ' + html
      );
    }
  }

  @IsTest
  static void blankLabelKeepsTags() {
    Assert.areEqual(
      '<td><p></p></td>',
      EPDF_MergeService.blankLabel('<td><p>Hello</p><img src="a"/></td>')
    );
    Assert.areEqual('<p></p>', EPDF_MergeService.blankLabel('lead<p>x</p>'));
  }

  @IsTest
  static void fullBatchFlow() {
    System.runAs(admin()) {
      Assert.isTrue(EPDF_BatchController.canManage());
      Id selId = EPDF_BatchController.saveSelection(selectionJson(null));
      EPDF_Selection__c saved = [
        SELECT Object__c, Clear_Field__c, Date_Field__c
        FROM EPDF_Selection__c
        WHERE Id = :selId
      ];
      Assert.areEqual('Contact', saved.Object__c);
      Assert.areEqual('Title', saved.Clear_Field__c);
      Assert.areEqual('Birthdate', saved.Date_Field__c);
      Assert.areEqual(1, EPDF_BatchController.getSelections().size());

      EPDF_BatchController.Summary s = EPDF_BatchController.getSummary(selId);
      Assert.areEqual(3, s.count);
      Assert.isFalse(s.tooMany);
      Assert.areEqual(
        [SELECT Id FROM Contact WHERE LastName = 'Able'].Id,
        s.firstRecordId
      );

      Id batchId = EPDF_BatchController.startBatch(selId);
      EPDF_Log__c log = [
        SELECT Status__c, Record_Count__c, Batch_Record_Ids__c, Template__c
        FROM EPDF_Log__c
        WHERE Id = :batchId
      ];
      Assert.areEqual(3, log.Record_Count__c);
      Assert.areEqual('Queued', log.Status__c);
      Assert.areEqual(templateId('Batch Letter'), log.Template__c);

      Test.startTest();
      EPDF_BatchController.RenderResult letters = EPDF_BatchController.renderBatch(
        batchId,
        'letters'
      );
      EPDF_BatchController.RenderResult labels = EPDF_BatchController.renderBatch(
        batchId,
        'labels'
      );
      Test.stopTest();
      Assert.isTrue(
        letters.printUrl.containsIgnoreCase('epdf_render'),
        letters.printUrl
      );
      Assert.isTrue(labels.printUrl.contains('kind=labels'), labels.printUrl);
      log = [
        SELECT Status__c, Content_Version_Id__c, Labels_Version_Id__c
        FROM EPDF_Log__c
        WHERE Id = :batchId
      ];
      Assert.areEqual('Generated', log.Status__c);
      Assert.areEqual(letters.contentVersionId, log.Content_Version_Id__c);
      Assert.areEqual(labels.contentVersionId, log.Labels_Version_Id__c);
      Assert.areEqual(
        2,
        [
          SELECT COUNT()
          FROM ContentDocumentLink
          WHERE LinkedEntityId = :batchId
        ]
      );
      EPDF_BatchController.RenderResult again = EPDF_BatchController.reprintBatch(
        batchId,
        'letters'
      );
      Assert.isTrue(again.printUrl.contains('kind=letters'));
      Assert.areEqual(0, again.saving, 'this selection does not save letters');

      // Bob's request changed after printing, so Mark as Sent leaves him alone.
      Contact bob = [SELECT Id FROM Contact WHERE LastName = 'Baker'];
      bob.Title = 'Different';
      update bob;

      Assert.areEqual(2, EPDF_BatchController.markSent(batchId));
      Contact ann = [
        SELECT Title, Birthdate
        FROM Contact
        WHERE LastName = 'Able'
      ];
      Assert.isNull(ann.Title);
      Assert.areEqual(Date.today(), ann.Birthdate);
      Assert.areEqual(
        'Different',
        [SELECT Title FROM Contact WHERE Id = :bob.Id].Title
      );
      Assert.areEqual(
        'Sent',
        [SELECT Status__c FROM EPDF_Log__c WHERE Id = :batchId].Status__c
      );
      try {
        EPDF_BatchController.markSent(batchId);
        Assert.fail('A batch can be marked as sent only once');
      } catch (AuraHandledException e) {
        Assert.isTrue(e.getMessage().contains('already'), e.getMessage());
      }

      Assert.areEqual(1, EPDF_BatchController.getSummary(selId).recent.size());
      Assert.areEqual(
        0,
        EPDF_BatchController.getSummary(selId).count,
        'everyone printed has been cleared'
      );
      try {
        EPDF_BatchController.startBatch(selId);
        Assert.fail('Nothing to print');
      } catch (AuraHandledException e) {
        Assert.isTrue(e.getMessage().contains('No records'), e.getMessage());
      }

      EPDF_BatchController.deleteSelection(selId);
      Assert.areEqual(0, [SELECT COUNT() FROM EPDF_Selection__c]);
    }
  }

  @IsTest
  static void renderPageServesBatches() {
    // Runs as an Empowered PDF admin: the packaging org grants field access only through the permission set.
    System.runAs(admin()) {
      EPDF_Selection__c sel = new EPDF_Selection__c(
        Name = 'Sel',
        Object__c = 'Contact',
        Filter__c = '{"Contact": {"where": "Title = \'LETTER\'"}}',
        Letter_Template__c = templateId('Batch Letter'),
        Label_Template__c = templateId('Batch Labels')
      );
      insert sel;
      Id batchId = EPDF_BatchController.startBatch(sel.Id);

      PageReference page = Page.EPDF_Render;
      page.getParameters().put('bid', batchId);
      page.getParameters().put('kind', 'labels');
      Test.setCurrentPage(page);
      EPDF_RenderController c = new EPDF_RenderController();
      Assert.isTrue(c.html.contains('Ann Able'), c.html);
      Assert.isTrue(c.css.contains('@page'));

      page.getParameters().put('kind', 'letters');
      c = new EPDF_RenderController();
      Assert.areEqual(3, c.html.countMatches('Dear '), c.html);
    }
  }

  @IsTest
  static void validationErrors() {
    System.runAs(admin()) {
      List<String> bad = new List<String>{
        '{"name": "", "objectApiName": "Contact"}',
        '{"name": "X", "objectApiName": "No_Such_Object__c"}',
        '{"name": "X", "objectApiName": "Contact"}',
        '{"name": "X", "objectApiName": "Account", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '"}',
        '{"name": "X", "objectApiName": "Contact", "labelTemplateId": "' +
        templateId('Batch Letter') +
        '"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "clearField": "Nope__c"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "clearField": "CreatedDate"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "dateField": "Title"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "filter": "{\\"Contact\\": {\\"where\\": \\"Nope__c = 1\\"}}"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "filter": "{\\"Contact\\": {\\"orderBy\\": \\"Name; DELETE\\"}}"}',
        '{"name": "X", "objectApiName": "Contact", "letterTemplateId": "' +
        templateId('Batch Letter') +
        '", "filter": "not json"}'
      };
      for (String json : bad) {
        try {
          EPDF_BatchController.saveSelection(json);
          Assert.fail('Should reject ' + json);
        } catch (AuraHandledException e) {
          Assert.isTrue(String.isNotBlank(e.getMessage()));
        }
      }
    }
  }

  @IsTest
  static void nonAdminsCannotEditSelections() {
    Profile p = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
    User u = new User(
      ProfileId = p.Id,
      LastName = 'Plain',
      Alias = 'plain',
      Email = 'plain@example.com',
      Username = 'epdf.plain.' +
        String.valueOf(Crypto.getRandomInteger()).replace('-', '') +
        '@example.com',
      TimeZoneSidKey = 'America/Los_Angeles',
      LocaleSidKey = 'en_US',
      EmailEncodingKey = 'UTF-8',
      LanguageLocaleKey = 'en_US'
    );
    insert u;
    System.runAs(u) {
      try {
        EPDF_BatchController.saveSelection(selectionJson(null));
        Assert.fail('Only admins can save');
      } catch (AuraHandledException e) {
        Assert.isTrue(e.getMessage().contains('admins'), e.getMessage());
      }
    }
  }

  @IsTest
  static void batchWithoutFieldUpdatesIsSentWhenItPrints() {
    // Runs as an Empowered PDF admin: the packaging org grants field access only through the permission set.
    System.runAs(admin()) {
      EPDF_Selection__c sel = new EPDF_Selection__c(
        Name = 'Sel',
        Object__c = 'Contact',
        Filter__c = '{"Contact": {"where": "Title = \'LETTER\'"}}',
        Letter_Template__c = templateId('Batch Letter')
      );
      insert sel;
      Assert.areEqual(3, EPDF_BatchController.getSummary(sel.Id).count);
      Id batchId = EPDF_BatchController.startBatch(sel.Id);
      Test.startTest();
      EPDF_BatchController.renderBatch(batchId, 'letters');
      EPDF_BatchController.renderBatch(batchId, 'letters'); // printing again works too
      Test.stopTest();
      EPDF_Log__c done = [
        SELECT Status__c, Sent_On__c
        FROM EPDF_Log__c
        WHERE Id = :batchId
      ];
      Assert.areEqual(
        'Sent',
        done.Status__c,
        'no field updates: the batch is done when it prints'
      );
      Assert.isNotNull(done.Sent_On__c);
      try {
        EPDF_BatchController.renderBatch(batchId, 'labels');
        Assert.fail('No label template');
      } catch (AuraHandledException e) {
        Assert.isTrue(
          e.getMessage().contains('label template'),
          e.getMessage()
        );
      }
    }
  }

  @IsTest
  static void printingLettersSavesEachOnTheAccount() {
    System.runAs(admin()) {
      Account acct = new Account(Name = 'Donor Household');
      insert acct;
      List<Contact> withAccount = [
        SELECT Id
        FROM Contact
        WHERE LastName IN ('Able', 'Baker')
      ];
      for (Contact c : withAccount) {
        c.AccountId = acct.Id;
      }
      update withAccount;
      Contact cy = [SELECT Id FROM Contact WHERE LastName = 'Cole'];

      EPDF_BatchController.SelectionDto d = (EPDF_BatchController.SelectionDto) System.JSON.deserialize(
        selectionJson(null),
        EPDF_BatchController.SelectionDto.class
      );
      d.saveTo = 'title';
      try {
        EPDF_BatchController.saveSelection(System.JSON.serialize(d));
        Assert.fail('Title is not a lookup');
      } catch (AuraHandledException e) {
        Assert.isTrue(e.getMessage().contains('lookup'), e.getMessage());
      }
      d.saveTo = 'accountid';
      Id selId = EPDF_BatchController.saveSelection(System.JSON.serialize(d));
      EPDF_BatchController.SelectionDto saved = EPDF_BatchController.getSelections()[0];
      Assert.areEqual('AccountId', saved.saveTo);
      Assert.areEqual('Account', saved.saveToLabel);
      Assert.areEqual('Contact', saved.objectLabel);

      Id batchId = EPDF_BatchController.startBatch(selId);
      Assert.areEqual(
        0,
        [SELECT COUNT() FROM EPDF_Log__c WHERE Batch__c = :batchId],
        'generating saves nothing yet'
      );

      Test.startTest();
      EPDF_BatchController.RenderResult labels = EPDF_BatchController.renderBatch(
        batchId,
        'labels'
      );
      Assert.areEqual(0, labels.saving, 'labels are not saved');
      EPDF_BatchController.RenderResult letters = EPDF_BatchController.renderBatch(
        batchId,
        'letters'
      );
      Assert.areEqual(3, letters.saving);
      Test.stopTest();
      Assert.areEqual(
        0,
        EPDF_BatchController.renderBatch(batchId, 'letters').saving,
        'reprinting saves nothing again'
      );

      List<EPDF_Log__c> copies = [
        SELECT Status__c, Error__c
        FROM EPDF_Log__c
        WHERE Batch__c = :batchId
      ];
      Assert.areEqual(3, copies.size());
      for (EPDF_Log__c l : copies) {
        Assert.areEqual('Generated', l.Status__c, 'error: ' + l.Error__c);
      }
      Assert.areEqual(
        2,
        [
          SELECT COUNT()
          FROM ContentDocumentLink
          WHERE LinkedEntityId = :acct.Id
        ]
      );
      Assert.areEqual(
        1,
        [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :cy.Id],
        'no Account: kept on the Contact'
      );
      Assert.areEqual(
        1,
        EPDF_BatchController.getSummary(selId).recent.size(),
        'copies are not listed as batches'
      );

      // Print again (after fixing the template) updates each saved copy as a new version of the same file.
      Assert.areEqual(
        'Generated',
        [SELECT Status__c FROM EPDF_Log__c WHERE Id = :batchId].Status__c,
        'field updates: waits for Mark as Sent'
      );
      EPDF_BatchController.RenderResult again = EPDF_BatchController.reprintBatch(
        batchId,
        'letters'
      );
      Assert.areEqual(3, again.saving);
      List<Id> copyIds = new List<Id>(
        new Map<Id, EPDF_Log__c>(
            [SELECT Id FROM EPDF_Log__c WHERE Batch__c = :batchId]
          )
          .keySet()
      );
      EPDF_Queueable.processLogs(copyIds); // the queued job, run here (the test's async jobs already ran)
      Assert.areEqual(
        2,
        [
          SELECT COUNT()
          FROM ContentDocumentLink
          WHERE LinkedEntityId = :acct.Id
        ],
        'still one file per letter'
      );
      Id cyDoc = [
        SELECT ContentDocumentId
        FROM ContentDocumentLink
        WHERE LinkedEntityId = :cy.Id
      ]
      .ContentDocumentId;
      Assert.areEqual(
        2,
        [SELECT COUNT() FROM ContentVersion WHERE ContentDocumentId = :cyDoc],
        'a new version of the same file'
      );
      Assert.areEqual(
        3,
        [
          SELECT COUNT()
          FROM EPDF_Log__c
          WHERE Batch__c = :batchId AND Status__c = 'Generated'
        ]
      );
    }
  }
}
