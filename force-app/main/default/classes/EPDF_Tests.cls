@IsTest
private class EPDF_Tests {
  private static final String ACCOUNT_BODY =
    '<p>Dear <strong>{{Name | upper}}</strong></p>' +
    '<p>{{#each Contacts}}</p>' +
    '<p>{{/each}}</p>' +
    '<table><tr><td><p>{{#each Contacts}}{{$index}}. {{LastName}}</p></td><td><p>{{Email}}{{/each}}</p></td></tr></table>' +
    '<p>{{AnnualRevenue | currency}} | {{count Contacts}} contacts for {{$param.year}}</p>' +
    '<p>{{#if Contacts}}has-contacts{{else}}no-contacts{{/if}}</p>' +
    '<p>{{#unless Description}}no-description{{/unless}}</p>' +
    '<p>{{Owner.Name | default:Nobody}} {{$today | date:yyyy}}</p>';

  @TestSetup
  static void setup() {
    Account a = new Account(Name = 'Acme Foundation', AnnualRevenue = 1234);
    insert a;
    insert new List<Contact>{
      new Contact(
        FirstName = 'Ann',
        LastName = 'Able',
        Email = 'ann@example.com',
        AccountId = a.Id
      ),
      new Contact(
        FirstName = 'Bob',
        LastName = 'Baker',
        Email = 'bob@example.com',
        AccountId = a.Id
      ),
      new Contact(FirstName = 'Cy', LastName = 'Nomail', AccountId = a.Id)
    };
    insert new List<EPDF_Template__c>{
      new EPDF_Template__c(
        Name = 'Account Letter',
        Root_Object__c = 'Account',
        Active__c = true,
        Body__c = ACCOUNT_BODY,
        Loop_Config__c = '{"Contacts": {"where": "Email != null AND CreatedDate = THIS_YEAR AND LastName != :skipName", "orderBy": "LastName ASC", "limit": 50}}',
        File_Name_Pattern__c = 'Letter {{Name}} {{$param.year}}'
      ),
      new EPDF_Template__c(
        Name = 'Contact Receipt',
        Root_Object__c = 'Contact',
        Active__c = true,
        Body__c = '<p>Dear {{FirstName}},</p><p>{{Account.Name}} — {{Account.AnnualRevenue | number:0}}</p>',
        File_Name_Pattern__c = 'Receipt {{$param.year}} - {{LastName}}',
        Email_Subject__c = 'Your {{$param.year}} receipt',
        Email_Body__c = '<p>Hi {{FirstName}}, your receipt is attached.</p>'
      )
    };
  }

  private static Map<String, String> accountParams() {
    return EPDF_MergeService.parseParams('year=2025; skipName=Zzz');
  }

  @IsTest
  static void rendersMergeTagsLoopsAndFormatters() {
    System.runAs(templateAdmin()) {
      EPDF_Template__c t = EPDF_MergeService.loadTemplate('Account Letter');
      Account a = [SELECT Id FROM Account LIMIT 1];

      EPDF_MergeService.RenderResult r = EPDF_MergeService.render(
          t,
          new Set<Id>{ a.Id },
          accountParams(),
          null
        )
        .get(a.Id);

      Assert.isTrue(r.html.contains('ACME FOUNDATION'), r.html);
      Assert.isTrue(r.html.contains('1. Able'), r.html);
      Assert.isTrue(r.html.contains('2. Baker'), r.html);
      Assert.isFalse(
        r.html.contains('Nomail'),
        'Loop filter should exclude contacts without email'
      );
      Assert.areEqual(
        2,
        r.html.countMatches('<tr>'),
        'Each contact should get its own table row: ' + r.html
      );
      Assert.isTrue(r.html.contains('$1,234.00'), r.html);
      Assert.isTrue(r.html.contains('2 contacts for 2025'), r.html);
      Assert.isTrue(r.html.contains('has-contacts'), r.html);
      Assert.isTrue(r.html.contains('no-description'), r.html);
      Assert.isTrue(
        r.html.contains(String.valueOf(Date.today().year())),
        r.html
      );
      Assert.areEqual('Letter Acme Foundation 2025', r.fileName);
    }
  }

  @IsTest
  static void formattersAndCoercion() {
    Assert.areEqual(
      '$1,234,567.89',
      EPDF_MergeService.formatValue(1234567.891, 'currency')
    );
    Assert.areEqual('-£5.00', EPDF_MergeService.formatValue(-5, 'currency:£'));
    Assert.areEqual(
      '1,234.6',
      EPDF_MergeService.formatValue(1234.56, 'number:1')
    );
    Assert.areEqual(
      'January 5, 2025',
      EPDF_MergeService.formatValue(Date.newInstance(2025, 1, 5), 'date')
    );
    Assert.areEqual(
      '01/05/2025',
      EPDF_MergeService.formatValue(
        Date.newInstance(2025, 1, 5),
        'date:MM/dd/yyyy'
      )
    );
    Assert.areEqual('n/a', EPDF_MergeService.formatValue(null, 'default:n/a'));
    Assert.areEqual('abc', EPDF_MergeService.formatValue('ABC', 'lower'));
    Assert.areEqual(2025, EPDF_MergeService.coerce('2025'));
    Assert.areEqual(
      Date.newInstance(2025, 12, 31),
      EPDF_MergeService.coerce('2025-12-31')
    );
    Assert.areEqual(true, EPDF_MergeService.coerce('true'));
    Assert.areEqual(1.5, EPDF_MergeService.coerce('1.5'));
    Assert.areEqual('text', EPDF_MergeService.coerce('text'));
    Assert.areEqual(
      '{"a":"1","b":"x"}',
      EPDF_MergeService.serializeParams(
        EPDF_MergeService.parseParams('B=x;a=1')
      )
    );
    Assert.areEqual(
      '2025',
      EPDF_MergeService.parseParams('{"year": 2025}').get('year')
    );
  }

  @IsTest
  static void templateErrorsAreReadable() {
    System.runAs(templateAdmin()) {
      List<String> badBodies = new List<String>{
        '{{NotAField__z}}',
        '{{#each NotARelationship}}x{{/each}}',
        '{{#each Contacts}}x',
        '{{/if}}',
        '{{Name | sparkle}}',
        '{{#each Contacts}}{{#each Contacts}}{{/each}}{{/each}}',
        '{{$mystery}}',
        '{{sum Contacts}}'
      };
      for (String body : badBodies) {
        EPDF_Template__c t = new EPDF_Template__c(
          Name = 'Bad',
          Root_Object__c = 'Account',
          Body__c = body
        );
        try {
          EPDF_MergeService.validate(t);
          Assert.fail('Expected an error for: ' + body);
        } catch (EPDF_MergeService.EPDFException e) {
          Assert.isNotNull(e.getMessage());
        }
      }
      try {
        EPDF_MergeService.validate(
          new EPDF_Template__c(
            Name = 'Bad',
            Root_Object__c = 'Nope__c',
            Body__c = 'x'
          )
        );
        Assert.fail('Expected unknown object error');
      } catch (EPDF_MergeService.EPDFException e) {
        Assert.isTrue(e.getMessage().contains('Nope__c'));
      }
      try {
        EPDF_Template__c t = EPDF_MergeService.loadTemplate('Account Letter');
        Account a = [SELECT Id FROM Account LIMIT 1];
        EPDF_MergeService.render(
          t,
          new Set<Id>{ a.Id },
          new Map<String, String>(),
          null
        );
        Assert.fail('Expected missing parameter error');
      } catch (EPDF_MergeService.EPDFException e) {
        Assert.isTrue(e.getMessage().contains('skipName'), e.getMessage());
      }
    }
  }

  @IsTest
  static void findsTemplateParams() {
    System.runAs(templateAdmin()) {
      EPDF_Template__c t = EPDF_MergeService.loadTemplate('Account Letter');
      Assert.areEqual(
        new List<String>{ 'skipname', 'year' },
        EPDF_MergeService.findParamNames(t)
      );
    }
  }

  @IsTest
  static void invocableGeneratesEmailsAndDedupes() {
    System.runAs(templateAdmin()) {
      Contact c = [SELECT Id FROM Contact WHERE LastName = 'Able'];
      EPDF_Invocable.Request req = new EPDF_Invocable.Request();
      req.template = 'Contact Receipt';
      req.recordId = c.Id;
      req.parameters = 'year=2025';
      req.sendEmail = true;

      Test.startTest();
      List<EPDF_Invocable.Result> first = EPDF_Invocable.generate(
        new List<EPDF_Invocable.Request>{ req }
      );
      Test.stopTest();

      Assert.areEqual('Queued', first[0].status, first[0].message);
      EPDF_Log__c log = [
        SELECT Status__c, Content_Version_Id__c, Error__c
        FROM EPDF_Log__c
        WHERE Id = :first[0].logId
      ];
      Assert.isNotNull(
        log.Content_Version_Id__c,
        'PDF should be saved: ' + log.Error__c
      );
      Assert.areNotEqual('Queued', log.Status__c);
      Assert.areEqual(
        1,
        [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :c.Id]
      );
      ContentVersion cv = [
        SELECT Title
        FROM ContentVersion
        WHERE Id = :log.Content_Version_Id__c
      ];
      Assert.areEqual('Receipt 2025 - Able', cv.Title);

      if (log.Status__c == 'Emailed') {
        List<EPDF_Invocable.Result> again = EPDF_Invocable.generate(
          new List<EPDF_Invocable.Request>{ req }
        );
        Assert.areEqual('Skipped', again[0].status);
      }
    }
  }

  @IsTest
  static void invocableSkipsAlreadyGenerated() {
    System.runAs(templateAdmin()) {
      Contact c = [SELECT Id FROM Contact WHERE LastName = 'Baker'];
      EPDF_Invocable.Request req = new EPDF_Invocable.Request();
      req.template = 'Contact Receipt';
      req.recordId = c.Id;
      req.parameters = 'year=2025';

      Test.startTest();
      EPDF_Invocable.generate(new List<EPDF_Invocable.Request>{ req });
      Test.stopTest();

      List<EPDF_Invocable.Result> again = EPDF_Invocable.generate(
        new List<EPDF_Invocable.Request>{ req }
      );
      Assert.areEqual('Skipped', again[0].status, again[0].message);
    }
  }

  @IsTest
  static void invocableReportsBadRequests() {
    Account a = [SELECT Id FROM Account LIMIT 1];
    EPDF_Invocable.Request missing = new EPDF_Invocable.Request();
    missing.template = 'No Such Template';
    missing.recordId = a.Id;

    EPDF_Invocable.Request noRecipient = new EPDF_Invocable.Request();
    noRecipient.template = 'Account Letter';
    noRecipient.recordId = a.Id;
    noRecipient.sendEmail = true;

    List<EPDF_Invocable.Result> res = EPDF_Invocable.generate(
      new List<EPDF_Invocable.Request>{ missing, noRecipient }
    );
    Assert.areEqual('Error', res[0].status);
    Assert.areEqual('Error', res[1].status);
  }

  @IsTest
  static void queueableHandlesRecipientWithoutEmail() {
    System.runAs(templateAdmin()) {
      Contact c = [SELECT Id FROM Contact WHERE LastName = 'Nomail'];
      EPDF_Invocable.Request req = new EPDF_Invocable.Request();
      req.template = 'Contact Receipt';
      req.recordId = c.Id;
      req.parameters = 'year=2025';
      req.sendEmail = true;

      Test.startTest();
      List<EPDF_Invocable.Result> res = EPDF_Invocable.generate(
        new List<EPDF_Invocable.Request>{ req }
      );
      Test.stopTest();

      EPDF_Log__c log = [
        SELECT Status__c, Error__c, Content_Version_Id__c
        FROM EPDF_Log__c
        WHERE Id = :res[0].logId
      ];
      Assert.areEqual('Failed', log.Status__c);
      Assert.isTrue(log.Error__c.contains('no email'), log.Error__c);
      Assert.isNotNull(log.Content_Version_Id__c, 'PDF should still be saved');
    }
  }

  /** A template builder: System Administrator profile plus the EPDF_Admin permission set. */
  private static User templateAdmin() {
    Profile p = [
      SELECT Id
      FROM Profile
      WHERE Name = 'System Administrator'
      LIMIT 1
    ];
    String key = String.valueOf(Crypto.getRandomInteger()).replace('-', '');
    User u = new User(
      ProfileId = p.Id,
      LastName = 'EpdfAdmin',
      Alias = 'epdfadm',
      Email = 'epdf.admin@example.com',
      Username = 'epdf.admin.' + key + '@example.com',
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
  static void controllerMethods() {
    System.runAs(templateAdmin()) {
      Account a = [SELECT Id FROM Account LIMIT 1];
      EPDF_Template__c t = EPDF_MergeService.loadTemplate('Account Letter');

      Boolean hasAccount = false;
      for (EPDF_Controller.Option o : EPDF_Controller.getObjectOptions()) {
        hasAccount = hasAccount || o.value == 'Account';
      }
      Assert.isTrue(hasAccount);

      Assert.isFalse(
        EPDF_Controller.getPicklistValues('Opportunity', 'StageName').isEmpty()
      );
      try {
        EPDF_Controller.getPicklistValues('Opportunity', 'No_Such_Field__c');
        Assert.fail('Expected an error for a missing field');
      } catch (AuraHandledException e) {
        Assert.isNotNull(e.getMessage());
      }

      Integer verified = [
        SELECT COUNT()
        FROM OrgWideEmailAddress
        WHERE IsVerified = TRUE
      ];
      Assert.areEqual(
        Math.min(verified, 500),
        EPDF_Controller.getOrgWideEmailAddresses().size()
      );

      EPDF_Controller.FieldTree tree = EPDF_Controller.getFieldTree('Account');
      Boolean hasContacts = false;
      for (EPDF_Controller.ChildInfo ci : tree.children) {
        hasContacts = hasContacts || ci.relationshipName == 'Contacts';
      }
      Assert.isTrue(hasContacts);
      Assert.isFalse(tree.fields.isEmpty());

      Assert.areEqual(
        1,
        EPDF_Controller.getTemplatesForObject('Account').size()
      );
      Assert.areEqual(2, EPDF_Controller.getAllTemplates().size());
      EPDF_Controller.TemplateDto loaded = EPDF_Controller.getTemplate(t.Id);
      Assert.areEqual(t.Id, loaded.id);
      Assert.areEqual('Account', loaded.rootObject);
      Assert.isFalse(String.isBlank(loaded.body));
      Assert.areEqual(2, EPDF_Controller.getTemplateParams(t.Id).size());

      String html = EPDF_Controller.previewHtml(
        t.Id,
        a.Id,
        'year=2025;skipName=x'
      );
      Assert.isTrue(html.contains('ACME FOUNDATION'));

      Id docId = EPDF_Controller.generatePdf(
        t.Id,
        a.Id,
        'year=2025;skipName=x'
      );
      Assert.isNotNull(docId);

      Id imageId = EPDF_Controller.saveImage(
        EncodingUtil.base64Encode(Blob.valueOf('img')),
        'image/png',
        'logo'
      );
      EPDF_Controller.ImageData img = EPDF_Controller.getImage(imageId);
      Assert.areEqual('image/png', img.contentType);
      Assert.areEqual(
        'img',
        EncodingUtil.base64Decode(img.base64Data).toString()
      );
      EPDF_Controller.TemplateDto dto = new EPDF_Controller.TemplateDto();
      dto.name = 'New Template';
      dto.rootObject = 'Contact';
      dto.active = true;
      dto.body =
        '<p>{{FirstName}}</p><img src="/sfc/servlet.shepherd/version/download/' +
        imageId +
        '"/>';
      String templateJson = System.JSON.serialize(dto);
      Id newId = EPDF_Controller.saveTemplate(
        templateJson,
        EncodingUtil.base64Encode(Blob.valueOf('docx')),
        'Letter.docx',
        new List<Id>{ imageId }
      );
      Assert.isNotNull(newId);
      Assert.areEqual(
        2,
        [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :newId]
      );

      Contact c = [SELECT Id FROM Contact WHERE LastName = 'Able'];
      Assert.isTrue(
        EPDF_Controller.previewTemplate(templateJson, c.Id, null)
          .contains('Ann')
      );

      Test.startTest();
      String status = EPDF_Controller.sendByEmail(newId, c.Id, null, true);
      Test.stopTest();
      Assert.isTrue(status.startsWith('Queued'), status);

      try {
        EPDF_Controller.saveTemplate(
          '{"name": "", "rootObject": "Account"}',
          null,
          null,
          null
        );
        Assert.fail('Expected error');
      } catch (AuraHandledException e) {
        Assert.isTrue(e.getMessage().contains('required'));
      }
    }
  }

  @IsTest
  static void pdfPageController() {
    System.runAs(templateAdmin()) {
      Account a = [SELECT Id FROM Account LIMIT 1];
      EPDF_Template__c t = EPDF_MergeService.loadTemplate('Account Letter');

      PageReference page = Page.EPDF_Render;
      page.getParameters().put('tid', t.Id);
      page.getParameters().put('rid', a.Id);
      page.getParameters().put('p', '{"year":"2025","skipname":"x"}');
      Test.setCurrentPage(page);
      EPDF_RenderController ctrl = new EPDF_RenderController();
      Assert.isTrue(ctrl.html.contains('ACME FOUNDATION'), ctrl.html);
      Assert.isTrue(ctrl.css.contains('@page'));

      page.getParameters().put('rid', 'bad');
      EPDF_RenderController broken = new EPDF_RenderController();
      Assert.isTrue(broken.html.contains('error'));
    }
  }
}
