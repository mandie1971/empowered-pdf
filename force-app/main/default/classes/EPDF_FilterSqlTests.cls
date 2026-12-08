@IsTest
private class EPDF_FilterSqlTests {
  @TestSetup
  static void setup() {
    insert new List<Contact>{
      new Contact(
        LastName = 'Alpha',
        Title = '50%_off',
        LeadSource = 'Web',
        Birthdate = Date.newInstance(1990, 5, 1)
      ),
      new Contact(
        LastName = 'Beta',
        Title = 'O\'Brien \\ Co',
        LeadSource = 'Phone Inquiry'
      ),
      new Contact(LastName = 'Gamma', Title = 'Manager')
    };
  }

  private static List<Contact> run(
    String whereText,
    Boolean allowParams,
    Map<String, Object> params
  ) {
    Map<String, Object> binds = new Map<String, Object>();
    EPDF_FilterSql.Result r = EPDF_FilterSql.build(
      Contact.SObjectType,
      whereText,
      EPDF_FilterSql.BIND_PREFIX,
      binds,
      allowParams,
      'test'
    );
    for (String name : r.paramNames) {
      binds.put(name, params.get(name));
    }
    String soql =
      'SELECT Id, LastName FROM Contact WHERE ' +
      r.soql +
      ' ORDER BY ' +
      EPDF_FilterSql.orderBy(Contact.SObjectType, 'lastname asc', 'test');
    return (List<Contact>) Database.queryWithBinds(
      soql,
      binds,
      AccessLevel.USER_MODE
    );
  }

  private static String names(List<Contact> rows) {
    List<String> out = new List<String>();
    for (Contact c : rows) {
      out.add(c.LastName);
    }
    return String.join(out, ',');
  }

  private static void assertRejected(String whereText, Boolean allowParams) {
    try {
      EPDF_FilterSql.build(
        Contact.SObjectType,
        whereText,
        EPDF_FilterSql.BIND_PREFIX,
        new Map<String, Object>(),
        allowParams,
        'test'
      );
      Assert.fail('Expected the filter to be rejected: ' + whereText);
    } catch (EPDF_MergeService.EPDFException e) {
      Assert.isTrue(String.isNotBlank(e.getMessage()));
    }
  }

  @IsTest
  static void acceptsEveryBuilderShape() {
    Test.startTest();
    Assert.areEqual(
      'Alpha,Beta,Gamma',
      names(run('LastName != null AND CreatedDate = THIS_YEAR', false, null))
    );
    Assert.areEqual(
      'Alpha,Beta',
      names(run('(LeadSource != null)', false, null))
    );
    Assert.areEqual(
      'Alpha,Beta',
      names(run('LeadSource IN (\'Web\', \'Phone Inquiry\')', false, null))
    );
    Assert.areEqual('Gamma', names(run('LeadSource = null', false, null)));
    Assert.areEqual(
      'Beta,Gamma',
      names(run('LeadSource NOT IN (\'Web\')', false, null))
    );
    Assert.areEqual('Alpha', names(run('LeadSource = \'Web\'', false, null)));
    Assert.areEqual(
      'Gamma',
      names(run('Title = \'Manager\' AND Birthdate = null', false, null))
    );
    Assert.areEqual('Alpha', names(run('Birthdate = 1990-05-01', false, null)));
    Assert.areEqual(
      'Alpha',
      names(
        run('Birthdate >= 1990-01-01 AND Birthdate < 1991-01-01', false, null)
      )
    );
    Assert.areEqual(
      'Alpha,Beta,Gamma',
      names(
        run(
          'CreatedDate = LAST_N_DAYS:30 AND CreatedDate >= 2000-01-01T00:00:00Z',
          false,
          null
        )
      )
    );
    Assert.areEqual(
      'Alpha,Beta,Gamma',
      names(
        run(
          'CALENDAR_YEAR(CreatedDate) = :year',
          true,
          new Map<String, Object>{ 'year' => Date.today().year() }
        )
      )
    );
    Assert.areEqual(
      'Beta,Gamma',
      names(
        run(
          'LastName != :skipName',
          true,
          new Map<String, Object>{ 'skipName' => 'Alpha' }
        )
      )
    );
    Assert.areEqual(
      'Alpha,Beta,Gamma',
      names(run('MailingCity = null AND AccountId = null', false, null))
    );
    Test.stopTest();
  }

  @IsTest
  static void likeAndQuotesAreMatchedLiterally() {
    // % and _ in the user's text are matched as characters, not wildcards.
    Assert.areEqual(
      'Alpha',
      names(run('Title LIKE \'50\\%\\_o%\'', false, null))
    );
    Assert.areEqual(
      'Alpha',
      names(run('Title LIKE \'%\\%\\_off%\'', false, null))
    );
    Assert.areEqual('', names(run('Title LIKE \'5\\_%\'', false, null)));
    // Quote and backslash inside a value.
    Assert.areEqual(
      'Beta',
      names(run('Title = \'O\\\'Brien \\\\ Co\'', false, null))
    );
    Assert.areEqual(
      'Beta',
      names(run('Title LIKE \'O\\\'Brien%\'', false, null))
    );
  }

  @IsTest
  static void valuesBecomeBindVariables() {
    Map<String, Object> binds = new Map<String, Object>();
    EPDF_FilterSql.Result r = EPDF_FilterSql.build(
      Contact.SObjectType,
      'title = \'x\' AND leadsource IN (\'a\')',
      'epdfF9',
      binds,
      false,
      'test'
    );
    Assert.areEqual('Title = :epdfF9_0 AND LeadSource IN :epdfF9_1', r.soql);
    Assert.areEqual('x', binds.get('epdfF9_0'));
    Assert.areEqual(new List<String>{ 'a' }, binds.get('epdfF9_1'));
    Assert.areEqual(
      '',
      EPDF_FilterSql.build(Contact.SObjectType, ' ', 'x', binds, false, 'test')
        .soql
    );
  }

  @IsTest
  static void rejectsAnythingTheBuilderDoesNotWrite() {
    // Injection attempts
    assertRejected('Title = \'x\' OR Id != null', false);
    assertRejected('Title = \'x\\\' OR Id != null', false);
    assertRejected('Id IN (SELECT ContactId FROM Case)', false);
    assertRejected('LeadSource IN (\'Web\') OR Id != null', false);
    assertRejected('LeadSource IN (\'Web\'), (\'x\')', false);
    assertRejected('Title = \'x\'; DELETE', false);
    assertRejected('Title = \'x\' AND (Id != null OR Id = null)', false);
    // Unknown or wrong-type fields and operators
    assertRejected('Nope__c = 1', false);
    assertRejected('Account.Name = \'x\'', false);
    assertRejected('Title = true', false);
    assertRejected('Title > \'x\'', false);
    assertRejected('Title = 5', false);
    assertRejected('Birthdate > 1990-01-01', false);
    assertRejected('Birthdate = 1990-1-1', false);
    assertRejected('CreatedDate = 2000-01-01T00:00:00Z', false);
    assertRejected('Title IN (\'Web\')', false);
    assertRejected('LeadSource INCLUDES (\'Web\')', false);
    assertRejected('Title LIKE \'%\'', false);
    assertRejected('Title LIKE \'a%b%\'', false);
    assertRejected('Title LIKE \'abc\'', false);
    assertRejected('AccountId != \'001000000000000\'', false);
    // Parameters only where allowed, and not with reserved names
    assertRejected('CALENDAR_YEAR(CreatedDate) = :year', false);
    assertRejected('LastName = :name', false);
    assertRejected('LastName = :epdfF0_0', true);
    assertRejected('Title = true', true);
    assertRejected('CALENDAR_YEAR(Title) = :year', true);
  }

  @IsTest
  static void checkboxFields() {
    System.runAs(templateAdmin()) {
      insert new List<EPDF_Template__c>{
        new EPDF_Template__c(
          Name = 'On',
          Root_Object__c = 'Contact',
          Body__c = 'x',
          Active__c = true
        ),
        new EPDF_Template__c(
          Name = 'Off',
          Root_Object__c = 'Contact',
          Body__c = 'x',
          Active__c = false
        )
      };
      Map<String, Object> binds = new Map<String, Object>();
      EPDF_FilterSql.Result r = EPDF_FilterSql.build(
        EPDF_Template__c.SObjectType,
        'active__c = TRUE',
        'b',
        binds,
        false,
        'test'
      );
      List<EPDF_Template__c> rows = Database.queryWithBinds(
        'SELECT Name FROM EPDF_Template__c WHERE ' + r.soql,
        binds,
        AccessLevel.USER_MODE
      );
      Assert.areEqual(1, rows.size());
      Assert.areEqual('On', rows[0].Name);
      for (
        String bad : new List<String>{
          'Active__c = null',
          'Active__c = \'true\'',
          'Active__c != true'
        }
      ) {
        try {
          EPDF_FilterSql.build(
            EPDF_Template__c.SObjectType,
            bad,
            'b',
            binds,
            true,
            'test'
          );
          Assert.fail('Expected rejection: ' + bad);
        } catch (EPDF_MergeService.EPDFException e) {
          Assert.isTrue(e.getMessage().contains('test'), e.getMessage());
        }
      }
    }
  }

  @IsTest
  static void orderByUsesRealFieldNames() {
    Assert.areEqual(
      'LastName DESC NULLS LAST, Title',
      EPDF_FilterSql.orderBy(
        Contact.SObjectType,
        'lastname desc nulls last , title',
        'test'
      )
    );
    for (
      String bad : new List<String>{
        'Nope__c',
        'LastName; x',
        'LastName ASC LIMIT 1',
        '',
        'Account.Name'
      }
    ) {
      try {
        EPDF_FilterSql.orderBy(Contact.SObjectType, bad, 'test');
        Assert.fail('Expected rejection: ' + bad);
      } catch (EPDF_MergeService.EPDFException e) {
        Assert.isTrue(
          e.getMessage().contains('Invalid sort order'),
          e.getMessage()
        );
      }
    }
  }

  @IsTest
  static void splitAndIgnoresQuotedAndNestedAnd() {
    Assert.areEqual(
      new List<String>{
        'Title = \'a AND b\'',
        'LeadSource IN (\'x\', \'y and z\')',
        'LastName != null'
      },
      EPDF_FilterSql.splitAnd(
        'Title = \'a AND b\' and LeadSource IN (\'x\', \'y and z\') AND LastName != null'
      )
    );
  }

  /** System Administrator plus EPDF_Admin, so user-mode checks can see the package's own fields. */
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
      LastName = 'EpdfFilter',
      Alias = 'epdffil',
      Email = 'epdf.filter@example.com',
      Username = 'epdf.filter.' + key + '@example.com',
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
}
