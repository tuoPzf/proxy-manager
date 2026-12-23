#!/usr/bin/env python3
"""Post-install health check for one distributor installation.

``bin/doctor`` runs this module. It never changes the installation: every check
is read-only and the subscription probe writes no report. Problems are printed
as bounded tokens with one suggestion each, and the process exits non-zero when
any check fails.

Checks:
  * tools present (python3, jq, ssh, scp, flock, curl), preferring ``vendor/``;
  * the packaged sampler binary ``vendor/xray-<arch>``;
  * config/devices/rules and the source registry exist, are owner-only and
    validate, as does every enabled source's configured ``url_file``;
  * state and sources are on the same filesystem;
  * the subscription can be fetched and parsed (content never printed);
  * per-device SSH host-key and privilege precheck (skippable).
"""
import sys as _sys
_sys.dont_write_bytecode = True

import argparse
import json
import os
import platform as platform_module
import shlex
import shutil
import stat
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
if str(HERE / 'v2') not in sys.path:
    sys.path.insert(0, str(HERE / 'v2'))
import config as config_module  # noqa: E402
import initctl  # noqa: E402


def _ps_quote(value):
    return "'" + str(value).replace("'", "''") + "'"


def _arch():
    machine = platform_module.machine().lower()
    if machine in ('x86_64', 'amd64'):
        return 'amd64'
    if machine in ('aarch64', 'arm64'):
        return 'arm64'
    return None


def _private_file(path):
    try:
        info = Path(path).lstat()
    except OSError:
        return False
    return (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and
            stat.S_IMODE(info.st_mode) & 0o077 == 0)


def _private_dir(path):
    try:
        info = Path(path).lstat()
    except OSError:
        return False
    return (stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and
            stat.S_IMODE(info.st_mode) == 0o700)


class Doctor:
    def __init__(self, config, skip_remote=False):
        self.config = config
        self.root = Path(config.must('install.root'))
        self.state = Path(config.must('install.state'))
        self.sources_dir = Path(config.must('sources.private_dir'))
        self.devices_file = Path(config.must('controller.devices_file'))
        self.rules_file = Path(config.must('controller.rules_file'))
        self.known_hosts = Path(config.get('transport.ssh.known_hosts') or '')
        self.skip_remote = skip_remote
        self.problems = []
        self.vendor = self.root / 'vendor'

    # -- reporting ------------------------------------------------------
    def ok(self, name):
        print('doctor: OK %s' % name)

    def problem(self, code, suggestion):
        self.problems.append(code)
        print('doctor: PROBLEM %s' % code)
        if suggestion:
            print('doctor: SUGGEST %s' % suggestion)

    def resolve(self, name):
        candidate = self.vendor / name
        if candidate.is_file() and os.access(str(candidate), os.X_OK):
            return str(candidate)
        return shutil.which(name)

    # -- checks ---------------------------------------------------------
    def tools(self):
        for name in ('python3', 'jq', 'ssh', 'scp', 'flock', 'curl'):
            found = self.resolve(name)
            if not found:
                self.problem('missing-tool-%s' % name,
                             'install %s or place it in %s' % (name, self.vendor))
            else:
                self.ok('tool-%s' % name)
        interpreter = self.config.must('python')
        if not (Path(interpreter).is_file() and os.access(interpreter, os.X_OK)):
            self.problem('missing-python-interpreter',
                         'set python to an executable interpreter')
        else:
            self.ok('python-interpreter')

    def xray(self):
        arch = _arch()
        if arch is None:
            self.problem('unsupported-arch', 'the sampler has no build for this CPU')
            return
        path = self.vendor / ('xray-' + arch)
        if path.is_file() and os.access(str(path), os.X_OK):
            self.ok('vendor-xray-%s' % arch)
        else:
            self.problem('missing-vendor-xray',
                         'stage D must place the control-side sampler at %s' % path)

    def platform_roots(self):
        """Configured device package roots: present and well formed."""
        for platform_name in ('linux', 'android', 'windows'):
            value = self.config.get('platform.%s.package_root' % platform_name)
            if not isinstance(value, str) or not value:
                self.problem('missing-package-root-%s' % platform_name,
                             'set platform.%s.package_root' % platform_name)
                continue
            if initctl.package_root_problem(platform_name, value):
                self.problem('invalid-package-root-%s' % platform_name,
                             'set platform.%s.package_root to an absolute directory '
                             '(no parent traversal)' % platform_name)
                continue
            self.ok('package-root-%s' % platform_name)

    def documents(self):
        if _private_file(self.config.source):
            self.ok('config-permissions')
        else:
            self.problem('config-permissions',
                         'chmod 0600 %s (owner-only)' % self.config.source)
        if not _private_file(self.devices_file):
            self.problem('devices-permissions',
                         'chmod 0600 %s' % self.devices_file)
        elif not self._validate('devices', self.devices_file):
            self.problem('invalid-devices', 'regenerate it with bin/add-device')
        else:
            self.ok('devices')
        if not _private_file(self.rules_file):
            self.problem('rules-permissions', 'chmod 0600 %s' % self.rules_file)
        elif not self._validate('rules', self.rules_file):
            self.problem('invalid-rules', 'restore the packaged default rules')
        else:
            self.ok('rules')
        if not _private_dir(self.state):
            self.problem('state-permissions', 'chmod 0700 %s' % self.state)
        else:
            self.ok('state')
        if not _private_dir(self.sources_dir):
            self.problem('sources-permissions', 'chmod 0700 %s' % self.sources_dir)
        else:
            self.ok('sources')
        registry = self.sources_dir / 'sources.json'
        if not _private_file(registry):
            self.problem('sources-file-permissions', 'chmod 0600 %s' % registry)
        else:
            self.ok('sources-sources.json')
        self._source_files()

    def _source_files(self):
        """Check the .url file of every enabled source at its configured path.

        ``sources.json`` is the only authority on file names: the legacy
        ``default.url`` is checked only when a source names it, while
        ``<id>.url`` and explicit ``url_file`` paths are checked in place.
        Disabled sources are skipped like the fetch stage skips them. File
        contents are never read or printed here.
        """
        registry = self.sources_dir / 'sources.json'
        if not _private_file(registry):
            return
        try:
            import sources as sources_module
        except Exception:
            return
        try:
            configured = sources_module.load_sources(self.sources_dir)
        except ValueError:
            return
        for source, settings in sorted(configured.items()):
            if not settings.get('enabled', True):
                self.ok('source-%s-disabled' % source)
                continue
            try:
                path = sources_module.url_file(self.sources_dir, settings)
            except (ValueError, TypeError):
                self.problem('invalid-source-file-%s' % source,
                             'set url_file for source %s to a .url file inside %s'
                             % (source, self.sources_dir))
                continue
            try:
                path.lstat()
            except OSError:
                self.problem('source-file-missing-%s' % source,
                             'create the .url file for source %s or disable/remove it'
                             % source)
                continue
            if not _private_file(path):
                self.problem('sources-file-permissions',
                             'chmod 0600 the .url file for source %s' % source)
                continue
            self.ok('source-%s' % source)

    def _validate(self, kind, path):
        cmd = [str(self.config.get('engine.shell') or '/bin/sh'),
               str(self.config.engine_path('engine.validate')), kind, str(path)]
        env = dict(os.environ)
        env['JQ'] = str(self.config.get('engine.jq') or 'jq')
        try:
            return subprocess.run(cmd, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  env=env).returncode == 0
        except OSError:
            return False

    def same_volume(self):
        try:
            a = os.stat(str(self.state)).st_dev
            b = os.stat(str(self.sources_dir)).st_dev
        except OSError:
            self.problem('same-volume-unverifiable', 'ensure state and sources exist')
            return
        if a != b:
            self.problem('state-sources-different-volume',
                         'put sources under the state filesystem')
        else:
            self.ok('same-volume')

    def subscription(self):
        try:
            import sources as sources_module
            import egress as egress_module
        except Exception:
            self.problem('subscription-engine-missing', 'reinstall the package')
            return
        try:
            configured = sources_module.load_sources(self.sources_dir)
        except ValueError:
            self.problem('invalid-sources-json', 'regenerate sources.json')
            return
        try:
            route = egress_module.normalize(self.config.get('sources.egress'))
        except ValueError:
            self.problem('invalid-source-egress', 'fix sources.egress')
            return
        old_path = os.environ.get('PATH', '')
        os.environ['PATH'] = str(self.vendor) + os.pathsep + old_path
        try:
            enabled = [(sid, settings) for sid, settings in configured.items()
                       if isinstance(settings, dict) and settings.get('enabled', True)]
            if not enabled:
                self.problem('no-enabled-sources', 'add a subscription with bin/set-subscription')
                return
            for _sid, settings in sorted(enabled):
                try:
                    sources_module.fetch_report(self.sources_dir, settings, route)
                except Exception as exc:
                    token = str(exc)
                    if not (token and token[0].isalpha() and
                            all(char.isalnum() or char in '-_' for char in token)):
                        token = 'failed'
                    self.problem('subscription-fetch-%s' % token,
                                 'check the subscription URL and egress')
                    return
            self.ok('subscription')
        finally:
            os.environ['PATH'] = old_path

    def devices(self):
        if not self._validate('devices', self.devices_file):
            self.ok('devices-remote-skipped')
            return
        try:
            document = json.loads(self.devices_file.read_text(encoding='utf-8'))
            entries = [d for d in document['devices'] if isinstance(d, dict)]
        except (OSError, ValueError, KeyError, TypeError):
            return
        if not entries:
            self.ok('devices-empty')
            return
        for entry in entries:
            ident = entry.get('id', '?')
            if entry.get('enabled', True) is False:
                self.ok('device-%s-disabled' % ident)
                continue
            if not self._remote_device(entry):
                return

    def _ssh(self, device, command):
        transport = device['transport']
        ssh_bin = self.resolve('ssh') or 'ssh'
        argv = [ssh_bin, '-p', str(transport['port']), '-i', str(transport['key']),
                '-o', 'BatchMode=yes',
                '-o', 'ConnectTimeout=%d' % int(self.config.get('transport.ssh.connect_timeout')),
                '-o', 'StrictHostKeyChecking=yes',
                '-o', 'UserKnownHostsFile=%s' % str(self.known_hosts)]
        if transport.get('proxy_command'):
            argv += ['-o', 'ProxyCommand=%s' % transport['proxy_command']]
        argv += ['%s@%s' % (transport['user'], transport['host']), command]
        try:
            return subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL,
                                  timeout=int(self.config.get('transport.ssh.connect_timeout')) + 5
                                  ).returncode == 0
        except (OSError, subprocess.SubprocessError):
            return False

    def _remote_device(self, device):
        ident = device['id']
        if self.skip_remote:
            self.ok('device-%s-skipped' % ident)
            return True
        if not self._ssh(device, 'true'):
            self.problem('ssh-host-key-%s' % ident,
                         'pin the host key: ssh-keyscan -p %s %s >> %s'
                         % (device['transport']['port'], device['transport']['host'],
                            self.known_hosts))
            return False
        self.ok('ssh-host-key-%s' % ident)
        platform = device.get('platform')
        privilege = device['transport'].get('privilege')
        if privilege == 'sudo':
            command = 'sudo -n true'
        elif privilege == 'su':
            command = 'su -c true'
        else:
            command = ('powershell -NoProfile -NonInteractive -Command '
                       '"$p=[Security.Principal.WindowsPrincipal]'
                       '[Security.Principal.WindowsIdentity]::GetCurrent();'
                       'if($p.IsInRole([Security.Principal.WindowsBuiltInRole]::'
                       'Administrator)){exit 0}else{exit 1}"')
        if not self._ssh(device, command):
            self.problem('privilege-%s-%s' % (platform, ident),
                         'grant %s without a password prompt' % privilege)
            return False
        self.ok('privilege-%s-%s' % (platform, ident))
        return self._device_root(device)

    def _device_root(self, device):
        """The configured package root is the tree this installation recorded.

        The path is first checked for shape (absolute, no traversal). On the
        device the package directory, its ``inbox`` and the installer's own
        ``state/installed.manifest`` must all be present: that record, not a
        directory name, is what says the tree belongs to a real installation.
        A different tree at the same path is therefore never mistaken for this
        one, and a pre-existing directory elsewhere has no effect.
        """
        ident = device['id']
        platform = device.get('platform')
        package = (device.get('paths') or {}).get('package')
        if not isinstance(package, str) or not package:
            self.problem('missing-device-root-%s' % ident,
                         'regenerate the inventory with bin/add-device')
            return False
        if initctl.package_root_problem(platform, package):
            self.problem('invalid-device-root-%s' % ident,
                         'the inventory path is not an absolute directory; '
                         'regenerate the device entry')
            return False
        if platform == 'windows':
            base = package.rstrip('\\/')
            command = ('powershell -NoProfile -NonInteractive -Command '
                       '"if ((Test-Path -LiteralPath ' + _ps_quote(base + '\\inbox') +
                       ') -and (Test-Path -LiteralPath ' +
                       _ps_quote(base + '\\state\\installed.manifest.json') +
                       ')) { exit 0 } else { exit 1 }"')
        else:
            base = package.rstrip('/')
            command = 'test -d %s && test -f %s' % (
                shlex.quote(base + '/inbox'),
                shlex.quote(base + '/state/installed.manifest'))
        if not self._ssh(device, command):
            self.problem('device-root-missing-%s' % ident,
                         'install the package on %s or fix paths.package' % ident)
            return False
        self.ok('device-root-%s' % ident)
        return True

    def run(self):
        self.tools()
        self.xray()
        self.platform_roots()
        self.documents()
        self.same_volume()
        self.subscription()
        self.devices()
        if self.problems:
            print('doctor: %d problem(s)' % len(self.problems))
            return 1
        print('doctor: all checks passed')
        return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description='Check one distributor installation.')
    parser.add_argument('--config', default=os.environ.get('PD_CONFIG'))
    parser.add_argument('--skip-remote', action='store_true',
                        help='skip SSH host-key and privilege checks')
    args = parser.parse_args(argv)
    if not args.config:
        print('doctor: missing --config', file=sys.stderr)
        return 2
    try:
        config = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('doctor: %s' % exc, file=sys.stderr)
        return 2
    return Doctor(config, skip_remote=args.skip_remote).run()


if __name__ == '__main__':
    sys.exit(main())
