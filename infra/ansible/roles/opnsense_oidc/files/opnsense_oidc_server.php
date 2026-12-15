<?php

/*
 * Declaratively set one pluggable authentication server (System → Access → Servers) in config.xml.
 * These entries are not an MVC model: core's system_authservers.php stores them flat under
 * <system><authserver>. This does what its Save button does: the connector's own validators run
 * over the submitted values, then the entry is written through the Config object (keeps backups).
 *
 * Usage: cd /usr/local/opnsense/mvc && php opnsense_oidc_server.php < spec.json
 * Spec:
 *   {"type": "openidconnect", "name": "Keycloak", "apply": false, "secret": ["openidconnect_client_secret"],
 *    "fields": {"openidconnect_app_code": "opnsense", "openidconnect_enabled": "0", ...}}
 * Only declared fields are compared and written; everything else on an existing entry stays
 * (notably openidconnect_subject_bindings, which the plugin's identity manager owns). A new entry
 * starts from the form defaults, like the GUI. Checkboxes: any non-empty value but "0" is on.
 * Output (JSON): {"changed": bool, "changes": [...], "errors": [...]}
 */

require_once('script/load_phalcon.php');
// the connectors' option lists call legacy helpers such as config_read_array()
require_once('/usr/local/etc/inc/config.inc');

use OPNsense\Auth\AuthenticationFactory;
use OPNsense\Core\Config;

$spec = json_decode(stream_get_contents(STDIN), true);
if (!is_array($spec) || empty($spec['type']) || empty($spec['name'])) {
    fwrite(STDERR, "invalid spec\n");
    exit(2);
}
$secret = $spec['secret'] ?? [];
$errors = [];
$changes = [];

$options = (new AuthenticationFactory())->listConfigOptions()[$spec['type']]['additionalFields'] ?? null;
if ($options === null) {
    fwrite(STDERR, "authentication server type {$spec['type']} is not available (plugin not installed?)\n");
    exit(2);
}
foreach ($spec['fields'] ?? [] as $name => $value) {
    if (!isset($options[$name])) {
        fwrite(STDERR, "unknown field: $name\n");
        exit(2);
    }
}

function is_on($value)
{
    return !empty($value);  // same test as the connector and core's checkbox: "0" and "" are off
}

function normalize($options, $name, $value)
{
    $value = (string)$value;
    return ($options[$name]['type'] ?? '') === 'checkbox' ? (is_on($value) ? '1' : '') : $value;
}

function set_text($parent, $name, $value)
{
    if (!isset($parent->{$name})) {
        $parent->addChild($name);
    }
    // textContent escapes; assigning through SimpleXML would not
    dom_import_simplexml($parent->{$name})->textContent = $value;
}

$system = Config::getInstance()->object()->system;
$existing = null;
$index = null;
$position = 0;
foreach ($system->authserver ?? [] as $server) {
    if ((string)$server->name === $spec['name']) {
        if ((string)$server->type !== $spec['type']) {
            $errors[] = "an authentication server named {$spec['name']} exists with type " . (string)$server->type;
        } elseif ($existing !== null) {
            $errors[] = "more than one authentication server is named {$spec['name']}";
        } else {
            $existing = $server;
            $index = $position;
        }
    }
    $position++;
}

// Desired values for every field of the form: declared, else what is stored, else the form default
$wanted = [];
foreach ($options as $name => $field) {
    if (array_key_exists($name, $spec['fields'] ?? [])) {
        $wanted[$name] = normalize($options, $name, $spec['fields'][$name]);
    } elseif ($existing !== null) {
        $wanted[$name] = normalize($options, $name, $existing->{$name} ?? '');
    } else {
        $wanted[$name] = normalize($options, $name, $field['default'] ?? '');
    }
}

if ($existing === null && empty($errors)) {
    $changes[] = sprintf('authserver: add %s (%s)', $spec['name'], $spec['type']);
}
foreach ($spec['fields'] ?? [] as $name => $unused) {
    $current = $existing === null ? null : normalize($options, $name, $existing->{$name} ?? '');
    if ($current === $wanted[$name]) {
        continue;
    }
    if ($existing !== null || $wanted[$name] !== normalize($options, $name, $options[$name]['default'] ?? '')) {
        $changes[] = in_array($name, $secret)
            ? sprintf('%s: <redacted> changed', $name)
            : sprintf('%s: %s -> %s', $name, $current ?? '<new>', $wanted[$name]);
    }
}

// Validate as the form would: the connector's validators read what a POST would carry
$_POST = ['type' => $spec['type'], 'name' => $spec['name']];
foreach ($wanted as $name => $value) {
    if ($value !== '' || ($options[$name]['type'] ?? '') !== 'checkbox') {
        $_POST[$name] = $value;
    }
}
if ($index !== null) {
    $_POST['id'] = (string)$index;
}
if (!preg_match('/^[a-z0-9_\+\-.\s]+$/i', $spec['name'])) {
    $errors[] = 'Invalid server name given.';
}
foreach ($options as $name => $field) {
    if (empty($field['validate'])) {
        continue;
    }
    try {
        foreach ($field['validate']($_POST[$name] ?? null) as $message) {
            $errors[] = $name . ': ' . $message;
        }
    } catch (\Throwable $e) {
        $errors[] = $name . ': validator failed: ' . $e->getMessage();
    }
}

if (!empty($changes) && empty($errors) && !empty($spec['apply'])) {
    if ($existing === null) {
        $existing = $system->addChild('authserver');
        set_text($existing, 'refid', uniqid());
        set_text($existing, 'type', $spec['type']);
        set_text($existing, 'name', $spec['name']);
    }
    foreach ($wanted as $name => $value) {
        // a new entry gets every field (like the GUI); an existing one only what is declared
        if (array_key_exists($name, $spec['fields'] ?? []) || !isset($existing->{$name})) {
            set_text($existing, $name, $value);
        }
    }
    Config::getInstance()->save();
}

echo json_encode(['changed' => !empty($changes), 'changes' => $changes, 'errors' => $errors]), PHP_EOL;
exit(empty($errors) ? 0 : 1);
