import { LightningElement } from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import canManage from '@salesforce/customPermission/EPDF_Manage_Templates';
import LOGO from '@salesforce/resourceUrl/EPDF_FullLogo';
// Schema imports pick up the package namespace automatically (ns__EPDF_Template__c once namespaced).
import TEMPLATE_OBJECT from '@salesforce/schema/EPDF_Template__c';
import LOG_OBJECT from '@salesforce/schema/EPDF_Log__c';

/** "ns__" when installed from a namespaced package, otherwise "". Tab names need it too. */
const NS_PREFIX = (TEMPLATE_OBJECT.objectApiName.match(/^(\w+?__)EPDF_Template__c$/) || ['', ''])[1];

export default class EpdfHome extends NavigationMixin(LightningElement) {
    sayHiUrl = 'mailto:mandie@agencyconsulting.org?subject=' + encodeURIComponent('Using Empowered PDF');

    /**
     * The logo's shape is used as a stencil (CSS mask) and filled with a color from the CSS, so it turns
     * cream in Salesforce dark mode and back to purple in light mode, the moment the user switches.
     */
    get logoStyle() {
        return `--epdf-logo: url("${LOGO}")`;
    }

    get canManage() {
        return !!canManage;
    }

    get exampleTag() {
        return '{{FirstName}}';
    }

    get yearParam() {
        return 'year=2025';
    }

    openBuilder() {
        this[NavigationMixin.Navigate]({ type: 'standard__navItemPage', attributes: { apiName: NS_PREFIX + 'EPDF_Builder' } });
    }

    openTemplates() {
        this[NavigationMixin.Navigate]({
            type: 'standard__objectPage',
            attributes: { objectApiName: TEMPLATE_OBJECT.objectApiName, actionName: 'list' },
            state: { filterName: 'Recent' }
        });
    }

    openLogs() {
        this[NavigationMixin.Navigate]({
            type: 'standard__objectPage',
            attributes: { objectApiName: LOG_OBJECT.objectApiName, actionName: 'list' },
            state: { filterName: 'Recent' }
        });
    }
}
