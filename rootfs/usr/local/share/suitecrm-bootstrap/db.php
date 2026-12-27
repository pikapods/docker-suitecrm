<?php
// Database access for the bootstrap, using the same driver as SuiteCRM. Every
// error exits non-zero so the caller can't mistake a failure for an empty result.

mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);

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

    $command = $argv[1] ?? '';
    switch ($command) {
        case 'ping':
            break;
        case 'count-users':
            $exists = $db->query("SHOW TABLES LIKE 'users'")->num_rows > 0;
            echo $exists ? $db->query('SELECT COUNT(*) FROM users')->fetch_row()[0] : 0;
            break;
        default:
            throw new InvalidArgumentException("unknown command '$command'");
    }
} catch (Throwable $e) {
    fwrite(STDERR, $e->getMessage() . "\n");
    exit(1);
}
