<?php
// Applies the parts of SuiteCRM's Upgrade Wizard that don't copy files, in the
// order of modules/UpgradeWizard/{commit,end}.php. Safe to repeat.
// Not covered: the wizard's three-way merge of customised layouts, which needs
// the previous release's files.
//
// Usage: php migrate.php <upgrade package dir>

const WIZARD_LOG = '/var/www/html/upgradeWizard.log';

function migrationLog($message)
{
    fwrite(STDERR, "[suitecrm-migrate] $message\n");
}

// Upstream code may die() with status 0, so success has to be explicit.
$completed = false;
$step = 'loading SuiteCRM';
register_shutdown_function(static function () {
    global $completed, $step;
    $wizardLog = is_file(WIZARD_LOG) ? file(WIZARD_LOG, FILE_IGNORE_NEW_LINES) : [];
    @unlink(WIZARD_LOG);
    foreach ($wizardLog as $line) {
        // Upstream treats post_end failures as non-fatal and only logs them.
        if (!$completed || preg_match('/ERROR|Could not|failed|did not complete|Unexpected error/i', $line)) {
            migrationLog("upstream: $line");
        }
    }
    if (!$completed) {
        migrationLog("FAILED while $step");
        exit(1);
    }
});

function step($name)
{
    $GLOBALS['step'] = $name;
    migrationLog($name);
}

$unzip_dir = $argv[1];
$versionFile = tempnam(sys_get_temp_dir(), 'sugar_version');
copy('/var/www/html/sugar_version.php', $versionFile);
$_SESSION = [
    'schema_change' => 'sugar',
    'silent_upgrade' => true,
    'step' => 'silent',
    'unzip_dir' => $unzip_dir,
    'sugar_version_file' => $versionFile,
];
$_REQUEST = ['silent' => true, 'upgradeWizard' => true, 'repair_silent' => '1'];

define('sugarEntry', true);
chdir('/var/www/html');
@unlink(WIZARD_LOG);
require_once 'include/entryPoint.php';
require_once 'modules/UpgradeWizard/uw_utils.php';
require_once 'modules/Administration/QuickRepairAndRebuild.php';
require_once 'modules/Administration/upgrade_custom_relationships.php';
require_once 'modules/Trackers/TrackerManager.php';

set_time_limit(0);
ini_set('memory_limit', '-1');

$current_language = 'en_us';
$app_strings = return_application_language($current_language);
$app_list_strings = return_app_list_strings_language($current_language);
$mod_strings = array_merge(
    return_module_language($current_language, 'Administration'),
    return_module_language($current_language, 'UpgradeWizard')
);
$current_user = BeanFactory::newBean('Users');
$current_user->getSystemUser();
$tracker = TrackerManager::getInstance();
$tracker->pause();
$tracker->unsetMonitors();

/** Runs upstream's schema repair and returns the SQL for every difference it found. */
function repairDatabase($execute)
{
    global $dictionary, $beanFiles, $mod_strings, $app_strings;
    $_REQUEST['execute'] = $execute;
    $GLOBALS['reload_vardefs'] = true;
    include 'modules/Administration/repairDatabase.php';
    return $sql;
}

step('running upstream post_install');
set_upgrade_vars();
initialize_session_vars();
require_once "$unzip_dir/scripts/post_install.php";
post_install();
if (!rebuildConfigFile($sugar_config, $sugar_version)) {
    throw new RuntimeException('could not write config.php');
}
if (function_exists('post_install_config_rebuild')) {
    post_install_config_rebuild();
}

step('rebuilding extensions');
upgrade_custom_relationships();
$repair = new RepairAndClear();
$repair->show_output = false;
$repair->module_list = [$mod_strings['LBL_ALL_MODULES']];
$repair->clearVardefs();
$repair->rebuildExtensions();
$repair->clearExternalAPICache();

step('repairing the database schema');
repairDatabase(true);
$repair->rebuildAuditTables();

$remaining = repairDatabase(false);
if (preg_match_all('#/\*\s*MISSING (?:TABLE:|IN DATABASE -) (\S+)#', $remaining, $missing)) {
    throw new RuntimeException('tables or columns still missing: ' . implode(', ', array_unique($missing[1])));
}
if (trim($remaining) !== '') {
    // Custom vardefs can differ from the database for good, so don't block the app.
    preg_match_all('#/\* Table : (\S+) \*/|for module : (\S+)#', $remaining, $tables);
    migrationLog('WARNING: differences left for review in Admin > Repair > Quick Repair and Rebuild: '
        . implode(', ', array_unique(array_filter(array_merge($tables[1], $tables[2])))));
}

step('rebuilding relationships and roles');
include 'modules/Administration/RebuildRelationship.php';
include 'modules/ACL/install_actions.php';

if (is_file("$unzip_dir/scripts/post_end.php")) {
    step('running upstream post_end');
    require_once "$unzip_dir/scripts/post_end.php";
    post_end();
}

step('upgrading connectors');
upgrade_connectors();

step('clearing caches');
$repair->clearVardefs();
$repair->clearJsLangFiles();
$repair->clearLanguageCache();

unlink($versionFile);
$completed = true;
migrationLog('completed');
