<?php
// Creates tables and columns that the current SuiteCRM code defines but the
// database lacks. Additive only: changes to existing columns and indexes are
// reported, not applied, so an admin can review them in Quick Repair.

define('sugarEntry', true);
chdir('/var/www/html');
require_once 'include/entryPoint.php';

set_time_limit(0);
$current_language = $sugar_config['default_language'];
$app_strings = return_application_language($current_language);
$app_list_strings = return_app_list_strings_language($current_language);
$current_user = BeanFactory::newBean('Users');
$current_user->getSystemUser();

function schemaLog($message)
{
    echo "[suitecrm-bootstrap] $message\n";
}

$db = DBManagerFactory::getInstance();
$tables = [];

foreach ($beanFiles as $class => $file) {
    if (!file_exists($file)) {
        continue;
    }
    require_once $file;
    $bean = new $class();
    if ($bean instanceof SugarBean && !isset($tables[$bean->table_name])) {
        $tables[$bean->table_name] = [
            $bean->getFieldDefinitions(),
            array_column($bean->getIndices(), null, 'name'),
            $dictionary[$bean->getObjectName()]['engine'] ?? null,
        ];
    }
}

include 'modules/TableDictionary.php';
foreach ($dictionary as $meta) {
    if (isset($meta['table'], $meta['fields'])) {
        $tables[$meta['table']] ??= [$meta['fields'], $meta['indices'] ?? [], $meta['engine'] ?? null];
    }
}
unset($tables[''], $tables['does_not_exist']);

$pending = [];
foreach ($tables as $table => [$fields, $indices, $engine]) {
    if (empty($fields)) {
        continue;
    }
    if (!$db->tableExists($table)) {
        $db->repairTableParams($table, $fields, $indices, true, $engine);
        schemaLog("created table $table");
        continue;
    }

    // With only absent columns and no indexes passed in, repairTableParams
    // has nothing to alter and can only add.
    $existing = $db->get_columns($table);
    $missing = array_filter($fields, static function ($def) use ($existing) {
        return !empty($def['name'])
            && !empty($def['type'])
            && ($def['source'] ?? 'db') === 'db'
            && !isset($existing[strtolower($def['name'])]);
    });
    if ($missing) {
        $db->repairTableParams($table, $missing, [], true, $engine);
        schemaLog("added to $table: " . implode(', ', array_column($missing, 'name')));
    }

    if ($db->repairTableParams($table, $fields, $indices, false, $engine) !== '') {
        $pending[] = $table;
    }
}

if ($pending) {
    schemaLog('column or index changes left for review in Admin > Repair > Quick Repair and Rebuild: '
        . implode(', ', $pending));
}
