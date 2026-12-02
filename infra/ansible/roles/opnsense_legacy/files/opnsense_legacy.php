<?php

/*
 * Declaratively manage a flat, keyed legacy config.xml section (e.g. <interfaces>)
 * through OPNsense's Config object. Config::save() keeps config.xml backups.
 *
 * Usage: php opnsense_legacy.php < spec.json
 * Spec:
 *   {"path": "interfaces", "apply": false, "force": false,
 *    "ignore": ["lo0"],                 # items never touched or reported
 *    "protected": ["wan", "opt5"],      # changes refused unless force
 *    "items": {"lan": {"if": "igc1", "ipaddr": "192.168.1.1", ...}}}
 * Each declared item is exact: live fields not listed are removed.
 * Output (JSON): {"changed", "changes", "touched", "unmanaged", "errors"}
 */

require_once('/usr/local/etc/inc/config.inc');

$spec = json_decode(stream_get_contents(STDIN), true);
if (!is_array($spec) || empty($spec['path']) || !isset($spec['items'])) {
    fwrite(STDERR, "invalid spec\n");
    exit(2);
}

$cfg = OPNsense\Core\Config::getInstance()->object();
$section = $cfg->{$spec['path']};
$ignore = $spec['ignore'] ?? [];
$protected = $spec['protected'] ?? [];
$changes = [];
$touched = [];
$errors = [];

$live = [];
foreach ($section->children() as $key => $node) {
    $live[$key] = $node;
}

foreach ($spec['items'] as $key => $fields) {
    $itemChanges = [];
    $node = $live[$key] ?? null;
    $current = [];
    if ($node !== null) {
        foreach ($node->children() as $name => $value) {
            if ($value->count() > 0) {
                $errors[] = "$key.$name is nested — not supported";
                continue;
            }
            $current[$name] = (string)$value;
        }
    } else {
        $itemChanges[] = "$key: add";
    }
    foreach ($fields as $name => $value) {
        if (!array_key_exists($name, $current)) {
            $itemChanges[] = sprintf('%s.%s: <unset> -> %s', $key, $name, $value);
        } elseif ($current[$name] !== (string)$value) {
            $itemChanges[] = sprintf('%s.%s: %s -> %s', $key, $name, $current[$name], $value);
        }
    }
    foreach (array_diff_key($current, $fields) as $name => $value) {
        $itemChanges[] = sprintf('%s.%s: %s -> <unset>', $key, $name, $value);
    }
    if (empty($itemChanges)) {
        continue;
    }
    if (in_array($key, $protected) && empty($spec['force'])) {
        $errors[] = "$key is protected (WAN or the management connection); re-run with force to change it";
    }
    $changes = array_merge($changes, $itemChanges);
    $touched[] = $key;

    if (!empty($spec['apply'])) {
        if ($node === null) {
            $node = $section->addChild($key);
        }
        foreach (array_keys(array_diff_key($current, $fields)) as $name) {
            unset($node->{$name});
        }
        foreach ($fields as $name => $value) {
            $node->{$name} = (string)$value;
        }
    }
}

$unmanaged = array_values(array_diff(array_keys($live), array_keys($spec['items']), $ignore));

if (!empty($touched) && empty($errors) && !empty($spec['apply'])) {
    OPNsense\Core\Config::getInstance()->save();
}

echo json_encode([
    'changed' => !empty($touched),
    'changes' => $changes,
    'touched' => $touched,
    'unmanaged' => $unmanaged,
    'errors' => $errors,
]), PHP_EOL;
exit(empty($errors) ? 0 : 1);
