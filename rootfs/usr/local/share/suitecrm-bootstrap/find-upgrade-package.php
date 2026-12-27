<?php
// Prints the bundled upstream upgrade package that accepts the given version.

[, $from, $target] = $argv;
$manifests = glob('/usr/local/share/suitecrm-upgrade/*/manifest.php');
foreach ($manifests as $file) {
    include $file;
    foreach ($manifest['acceptable_suitecrm_versions']['regex_matches'] as $regex) {
        if (preg_match("/$regex/", $from)) {
            echo dirname($file);
            exit(0);
        }
    }
}

// An X.Y.0 release has no package for its own series, but can still need a re-run.
if ($from === $target && $manifests) {
    echo dirname($manifests[0]);
    exit(0);
}
exit(1);
