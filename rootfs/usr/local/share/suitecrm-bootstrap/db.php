<?php
// Database access for the bootstrap, using the same driver as SuiteCRM. Every
// error exits non-zero so the caller can't mistake a failure for an empty result.

mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
const CATEGORY = 'docker_image';

try {
    $db = mysqli_init();
    $db->options(MYSQLI_OPT_CONNECT_TIMEOUT, 5);
    $db->real_connect(
        getenv('DB_HOST'),
        getenv('DB_USER'),
        getenv('DB_PASS'),
        getenv('DB_NAME'),
        (int) (getenv('DB_PORT') ?: 3306)
    );

    [, $command, $name, $value] = $argv + [null, null, null, null];
    switch ($command) {
        case 'ping':
            break;
        case 'count-users':
            $exists = $db->query("SHOW TABLES LIKE 'users'")->num_rows > 0;
            echo $exists ? $db->query('SELECT COUNT(*) FROM users')->fetch_row()[0] : 0;
            break;
        case 'get':
            $stmt = $db->prepare('SELECT value FROM config WHERE category = ? AND name = ?');
            $stmt->execute([CATEGORY, $name]);
            echo $stmt->get_result()->fetch_row()[0] ?? '';
            break;
        case 'set':
        case 'delete':
            $db->begin_transaction();
            $db->prepare('DELETE FROM config WHERE category = ? AND name = ?')->execute([CATEGORY, $name]);
            if ($command === 'set') {
                $db->prepare('INSERT INTO config (category, name, value) VALUES (?, ?, ?)')
                    ->execute([CATEGORY, $name, $value]);
            }
            $db->commit();
            break;
        default:
            throw new InvalidArgumentException("unknown command '$command'");
    }
} catch (Throwable $e) {
    fwrite(STDERR, $e->getMessage() . "\n");
    exit(1);
}
