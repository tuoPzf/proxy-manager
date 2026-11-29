#!/usr/bin/env python3
"""Configuration loading, schema validation and value lookup.

The configuration is one JSON document that holds every host-specific value:
installation paths, the Python interpreter, unit names, schedule, controller
files, engine assets, the private source directory, the subscription egress,
the Ansible transport and the device package roots. Nothing of that lives in
code.

The document is validated against ``config/config.schema.json`` with the small
draft-07 subset implemented here, so no third-party package is required on the
controller. There is no built-in fallback: a key that is absent is an error, and
``config/config.example.json`` is the complete starting point.

CLI (used by the manager scripts so they never repeat a default):

    config.py --config FILE --get install.root
    config.py --config FILE --validate [--schema FILE]
    config.py --defaults [--key install.root]
"""
import sys as _sys
_sys.dont_write_bytecode = True

import argparse
import json
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


class ConfigError(Exception):
    """The document is unreadable, malformed or does not match the schema."""


def example_path():
    """The shipped example that supplies the documented defaults."""
    return HERE.parent / 'config' / 'config.example.json'


def _type_matches(value, name):
    if name == 'object':
        return isinstance(value, dict)
    if name == 'array':
        return isinstance(value, list)
    if name == 'string':
        return isinstance(value, str)
    if name == 'integer':
        return isinstance(value, int) and not isinstance(value, bool)
    if name == 'number':
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if name == 'boolean':
        return isinstance(value, bool)
    if name == 'null':
        return value is None
    return False


def _resolve_ref(schema, root):
    ref = schema['$ref']
    if not ref.startswith('#/'):
        raise ConfigError('unsupported $ref: %s' % ref)
    node = root
    for part in ref[2:].split('/'):
        if part not in node:
            raise ConfigError('unresolved $ref: %s' % ref)
        node = node[part]
    return node


def _validate(value, schema, root, path):
    if '$ref' in schema:
        return _validate(value, _resolve_ref(schema, root), root, path)
    if 'anyOf' in schema or 'oneOf' in schema:
        key = 'anyOf' if 'anyOf' in schema else 'oneOf'
        hits = 0
        for candidate in schema[key]:
            try:
                _validate(value, candidate, root, path)
            except ConfigError:
                continue
            hits += 1
        if hits == 0 or (key == 'oneOf' and hits > 1):
            raise ConfigError('%s: does not match %s' % (path, key))
        return
    if 'allOf' in schema:
        for candidate in schema['allOf']:
            _validate(value, candidate, root, path)
    expected = schema.get('type')
    if expected is not None:
        names = expected if isinstance(expected, list) else [expected]
        if not any(_type_matches(value, name) for name in names):
            raise ConfigError('%s: expected %s' % (path, '/'.join(names)))
    if 'const' in schema and value != schema['const']:
        raise ConfigError('%s: must equal %r' % (path, schema['const']))
    if 'enum' in schema and value not in schema['enum']:
        raise ConfigError('%s: not one of %r' % (path, schema['enum']))
    if isinstance(value, str):
        if 'pattern' in schema and not re.search(schema['pattern'], value):
            raise ConfigError('%s: does not match %s' % (path, schema['pattern']))
        if 'minLength' in schema and len(value) < schema['minLength']:
            raise ConfigError('%s: too short' % path)
        if 'maxLength' in schema and len(value) > schema['maxLength']:
            raise ConfigError('%s: too long' % path)
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        if 'minimum' in schema and value < schema['minimum']:
            raise ConfigError('%s: below minimum' % path)
        if 'maximum' in schema and value > schema['maximum']:
            raise ConfigError('%s: above maximum' % path)
    if isinstance(value, list):
        if 'minItems' in schema and len(value) < schema['minItems']:
            raise ConfigError('%s: too few items' % path)
        if 'maxItems' in schema and len(value) > schema['maxItems']:
            raise ConfigError('%s: too many items' % path)
        item_schema = schema.get('items')
        if isinstance(item_schema, dict):
            for index, item in enumerate(value):
                _validate(item, item_schema, root, '%s[%d]' % (path, index))
    if isinstance(value, dict):
        required = schema.get('required', [])
        for name in required:
            if name not in value:
                raise ConfigError('%s: missing required key %r' % (path, name))
        properties = schema.get('properties', {})
        additional = schema.get('additionalProperties', True)
        for name, item in value.items():
            if name in properties:
                _validate(item, properties[name], root, '%s.%s' % (path, name))
            elif additional is False:
                raise ConfigError('%s: unexpected key %r' % (path, name))
            elif isinstance(additional, dict):
                _validate(item, additional, root, '%s.%s' % (path, name))


def validate_against(value, schema):
    _validate(value, schema, schema, '$')


def load_schema(path=None):
    path = Path(path) if path else HERE.parent / 'config' / 'config.schema.json'
    try:
        return json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as exc:
        raise ConfigError('cannot read schema %s: %s' % (path, exc))


def read_document(path):
    try:
        data = json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError) as exc:
        raise ConfigError('cannot read configuration %s: %s' % (path, exc))
    if not isinstance(data, dict):
        raise ConfigError('configuration must be a JSON object')
    return data


class Config:
    """Resolved configuration with dotted lookup and path helpers."""

    def __init__(self, data, source=None):
        self.raw = data
        self.source = Path(source) if source else None
        self.data = data

    def get(self, dotted, default=None):
        node = self.data
        for part in dotted.split('.'):
            if not isinstance(node, dict) or part not in node:
                return default
            node = node[part]
        return node

    def must(self, dotted):
        value = self.get(dotted)
        if value is None:
            raise ConfigError('missing configuration key: %s' % dotted)
        return value

    def base_dir(self):
        """Directory relative ``controller`` file entries resolve against."""
        return self.source.parent if self.source else Path.cwd()

    def install_root(self):
        return Path(self.must('install.root'))

    def engine_path(self, dotted):
        """Resolve an ``engine.*`` entry, relative to the installation root."""
        value = Path(self.must(dotted))
        return value if value.is_absolute() else self.install_root() / value

    def controller_path(self, dotted):
        """Resolve a ``controller.*`` file entry against the config directory."""
        value = Path(self.must(dotted))
        return value if value.is_absolute() else self.base_dir() / value

    def state_path(self, override=None):
        return Path(override) if override else Path(self.must('install.state'))


def load(path=None, schema_path=None, require_schema=True):
    """Load and validate one configuration document.

    ``PD_CONFIG`` is the fallback for ``--config``. There is no implicit path:
    installing or running without an explicit configuration is an error, so the
    operator always sees which document was used.
    """
    path = path or os.environ.get('PD_CONFIG')
    if not path:
        raise ConfigError('configuration file not given (--config or PD_CONFIG)')
    document = read_document(path)
    if require_schema:
        validate_against(document, load_schema(schema_path))
    return Config(document, path)


def load_with_schema(path, schema_path):
    document = read_document(path)
    validate_against(document, load_schema(schema_path))
    return Config(document, path)


def load_example():
    """The shipped example document, validated like a real configuration."""
    document = read_document(example_path())
    validate_against(document, load_schema())
    return document


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--config', help='configuration file (default: PD_CONFIG or contract default)')
    parser.add_argument('--schema', help='schema file (default: package config/config.schema.json)')
    parser.add_argument('--get', help='print one dotted configuration value')
    parser.add_argument('--defaults', action='store_true', help='print contract defaults')
    parser.add_argument('--key', help='with --defaults, print only this dotted key')
    parser.add_argument('--validate', action='store_true', help='validate the configuration and exit')
    parser.add_argument('--resolve', help='resolve one path key (engine.* or controller.*)')
    args = parser.parse_args(argv)

    try:
        if args.defaults:
            data = load_example()
            if args.key:
                node = data
                for part in args.key.split('.'):
                    try:
                        node = node[part]
                    except (KeyError, TypeError):
                        raise ConfigError('unknown default key: %s' % args.key)
                print(node if isinstance(node, str) else json.dumps(node))
            else:
                print(json.dumps(data, indent=2, sort_keys=True))
            return 0
        cfg = load(args.config, args.schema)
        if args.validate:
            print('configuration valid: %s' % (args.config or cfg.source))
            return 0
        if args.get:
            value = cfg.get(args.get)
            if value is None:
                raise ConfigError('unknown key: %s' % args.get)
            print(value if isinstance(value, str) else json.dumps(value))
            return 0
        if args.resolve:
            if args.resolve.startswith('engine.'):
                print(cfg.engine_path(args.resolve))
            else:
                print(cfg.controller_path(args.resolve))
            return 0
        parser.print_help()
        return 2
    except ConfigError as exc:
        print('config: %s' % exc, file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
