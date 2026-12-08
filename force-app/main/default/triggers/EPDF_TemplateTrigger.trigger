/**
 * No longer used since 1.3: there's no template limit anymore, so this trigger does nothing.
 * Kept because Salesforce doesn't let a released managed package remove a trigger.
 */
trigger EPDF_TemplateTrigger on EPDF_Template__c (before insert, before update) {
}
