<?php

/*
 * Declaratively set fields/collections of an OPNsense MVC model from the shell.
 * Same model + validation the GUI/API use; Config::save() keeps config.xml backups.
 *
 * Usage: cd /usr/local/opnsense/mvc && php opnsense_model.php < spec.json
 * Spec:
 *   {"class": "OPNsense\\Unbound\\Unbound", "apply": false, "secret": ["general.apikey"],
 *    "fields": {"general.port": "5353"},
 *    "collections": [{"path": "dots.dot", "key": ["server", "port"], "exclusive": true,
 *                     "items": [{"server": "9.9.9.9", "port": "853", ...}]}]}
 * Output (JSON): {"changed": bool, "changes": [...], "errors": [...]}
 */

require_once('script/load_phalcon.php');

$spec = json_decode(stream_get_contents(STDIN), true);
if (!is_array($spec) || empty($spec['class'])) {
    fwrite(STDERR, "invalid spec\n");
    exit(2);
}

$mdl = new $spec['class']();
$changes = [];
$secret = $spec['secret'] ?? [];

function item_key($item, $key)
{
    return implode('|', array_map(fn($k) => (string)($item[$k] ?? ''), $key));
}

foreach ($spec['fields'] ?? [] as $path => $value) {
    $node = $mdl->getNodeByReference($path);
    if ($node === null) {
        fwrite(STDERR, "unknown field: $path\n");
        exit(2);
    }
    if ((string)$node !== (string)$value) {
        $changes[] = in_array($path, $secret)
            ? sprintf('%s: <redacted> changed', $path)
            : sprintf('%s: %s -> %s', $path, (string)$node, $value);
        $node->setValue((string)$value);
    }
}

foreach ($spec['collections'] ?? [] as $coll) {
    $array = $mdl->getNodeByReference($coll['path']);
    if ($array === null) {
        fwrite(STDERR, "unknown collection: {$coll['path']}\n");
        exit(2);
    }
    $existing = [];
    $duplicates = [];  // live items sharing a key with an earlier one
    foreach ($array->iterateItems() as $uuid => $node) {
        $fields = [];
        foreach ($node->iterateItems() as $name => $field) {
            $fields[$name] = (string)$field;
        }
        $k = item_key($fields, $coll['key']);
        if (isset($existing[$k])) {
            $duplicates[] = ['key' => $k, 'uuid' => $uuid];
            continue;
        }
        $existing[$k] = ['uuid' => $uuid, 'node' => $node, 'fields' => $fields];
    }
    $wanted = [];
    foreach ($coll['items'] as $item) {
        $k = item_key($item, $coll['key']);
        $wanted[$k] = true;
        if (!isset($existing[$k])) {
            $changes[] = sprintf('%s: add %s', $coll['path'], $k);
            $array->add()->setNodes(array_map('strval', $item));
            continue;
        }
        foreach ($item as $name => $value) {
            if (($existing[$k]['fields'][$name] ?? null) !== (string)$value) {
                $changes[] = sprintf('%s[%s].%s: %s -> %s', $coll['path'], $k, $name,
                    $existing[$k]['fields'][$name] ?? '<unset>', $value);
            }
        }
        $existing[$k]['node']->setNodes(array_map('strval', $item));
    }
    if (!empty($coll['exclusive'])) {
        foreach ($existing as $k => $e) {
            // Virtual items (built-in/plugin runtime entries) have name-based ids, never UUIDs
            $persisted = preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/', $e['uuid']);
            if (!isset($wanted[$k]) && $persisted) {
                $changes[] = sprintf('%s: remove %s', $coll['path'], $k);
                $array->del($e['uuid']);
            }
        }
        foreach ($duplicates as $d) {
            $changes[] = sprintf('%s: remove duplicate %s (%s)', $coll['path'], $d['key'], $d['uuid']);
            $array->del($d['uuid']);
        }
    } elseif (!empty($duplicates)) {
        fwrite(STDERR, "duplicate keys in {$coll['path']}: " . implode(', ', array_column($duplicates, 'key')) . "\n");
        exit(2);
    }
}

$errors = [];
foreach ($mdl->performValidation() as $msg) {
    $errors[] = $msg->getField() . ': ' . $msg->getMessage();
}

if (!empty($changes) && empty($errors) && !empty($spec['apply'])) {
    $mdl->serializeToConfig();
    OPNsense\Core\Config::getInstance()->save();
}

echo json_encode(['changed' => !empty($changes), 'changes' => $changes, 'errors' => $errors]), PHP_EOL;
exit(empty($errors) ? 0 : 1);
