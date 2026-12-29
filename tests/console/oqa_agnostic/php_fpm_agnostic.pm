# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the php-fpm functional and configuration tests
# Package: php8-fpm netcat-openbsd
# Maintainer: Leo Manfredi <leo.manfredi@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use version_utils 'php_version';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    my ($php, $php_pkg, $php_ver) = php_version();
    # netcat is the FastCGI client for the unix socket; the test reports a
    # failing point instead of skipping when it is missing.
    install_package("$php_pkg-fpm netcat-openbsd", trup_continue => 1);
    record_info('packages', script_output("rpm -q $php_pkg-fpm netcat-openbsd", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testPhpFpm',
            domain => 'console',
            # One hung FastCGI request plus the remaining checks must still fit,
            # so the TAP stream and its "not ok" lines are seen (a run takes
            # under 30 s on a clean VM).
            run_timeout => 300,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
