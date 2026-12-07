#!/usr/bin/perl
#
# standalone_ldap_diag.pl
#
# Standalone diagnostic for the SME Server accounts/LDAP database, as used by
# the smeserver-password package.  It reproduces the exact code path that the
# manager panel and event actions use (esmith::AccountsDB::UTF8 / ConfigDB), and
# additionally probes the underlying LDAP directory directly so that a broken
# backend can be distinguished from a broken esmith wrapper.
#
# Run as root ON the SME server under test:
#     perl tests/ldap_diag.pl
# or copy it to the server and run:
#     perl ldap_diag.pl
#
# Exit status:
#     0  all checks passed
#     1  at least one check FAILED
#     2  a required Perl module is missing (cannot even attempt the check)
#
# It is read-only: it never modifies the DB, LDAP, or any file.

use strict;
use warnings;

# ---------------------------------------------------------------------------
# small pass/fail harness
# ---------------------------------------------------------------------------
my $failures = 0;
my $skips    = 0;

sub check {
    my ($label, $ok, $detail) = @_;
    $detail = '' unless defined $detail;
    if ($ok) {
        print "PASS  $label\n";
        print "        $detail\n" if length $detail;
    } else {
        print "FAIL  $label\n";
        print "        $detail\n" if length $detail;
        $failures++;
    }
}

sub skip {
    my ($label, $reason) = @_;
    print "SKIP  $label  ($reason)\n";
    $skips++;
}

# ---------------------------------------------------------------------------
# 0. running as root?
# ---------------------------------------------------------------------------
print "== LDAP / AccountsDB diagnostic ===\n";
my $caller = scalar getpwuid($>) || $>;
print "Running as: $caller (uid $>)\n";
print "\n";

# ---------------------------------------------------------------------------
# 1. esmith ConfigDB (used by every panel + event action)
# ---------------------------------------------------------------------------
print "-- 1. esmith::ConfigDB::UTF8 (configuration db) --\n";
my $cdb_ok = 0;
eval {
    require esmith::ConfigDB::UTF8;
    my $cdb = esmith::ConfigDB::UTF8->open();
    check("ConfigDB open()", defined $cdb, defined $cdb ? "handle ok" : "undef returned");
    if ($cdb) {
        my $aging = $cdb->get('passwordaging');
        my $strength = $cdb->get('passwordstrength');
        my $history = $cdb->get('passwordhistory');
        check("ConfigDB key 'passwordaging'", defined $aging, "get => " . (defined $aging ? 'ok' : 'undef'));
        check("ConfigDB key 'passwordstrength'", defined $strength, "get => " . (defined $strength ? 'ok' : 'undef'));
        check("ConfigDB key 'passwordhistory'", defined $history, "get => " . (defined $history ? 'ok' : 'undef'));
        $cdb_ok = 1 if defined $aging;
    }
};
if ($@) {
    check("ConfigDB open/read", 0, "exception: $@");
}
print "\n";

# ---------------------------------------------------------------------------
# 2. esmith AccountsDB -- the path the panel and events actually use.
#    In an LDAP-backed server this maps onto the LDAP directory.
# ---------------------------------------------------------------------------
print "-- 2. esmith::AccountsDB::UTF8 (accounts / LDAP db) --\n";

my $adb_ok       = 0;
my $have_accounts = 0;
eval {
    require esmith::AccountsDB::UTF8;

    # open_ro first (matches user-passwd-expiration action)
    my $adb_ro = esmith::AccountsDB::UTF8->open_ro();
    check("AccountsDB open_ro()", defined $adb_ro, defined $adb_ro ? "handle ok" : "undef returned");

    # then read-write open (matches get_users_table / modify_password_age_for_users)
    my $adb = esmith::AccountsDB::UTF8->open();
    check("AccountsDB open()", defined $adb, defined $adb ? "handle ok" : "undef returned");
    return unless $adb;

    $adb_ok = 1;

    # enumerate users (list context, like the package does:  for my $user ($adb->users) )
    my @users;
    my $users_err = '';
    eval { @users = $adb->users };
    if ($@) {
        $users_err = $@;
    }
    if ($users_err) {
        check("AccountsDB users() enumeration", 0, "exception: $users_err");
    } else {
        my $count = scalar @users;
        $have_accounts = ($count > 0);
        check("AccountsDB users() enumeration", 1, "found $count user record(s): " .
              join(", ", map { $_->key } @users));
    }

    # admin account must exist
    my $admin = eval { $adb->get('admin') };
    if ($@) {
        check("AccountsDB get('admin')", 0, "exception: $@");
    } else {
        check("AccountsDB get('admin')", defined $admin, defined $admin ? "record ok" : "undef (admin missing!)");
    }

    # read a few properties on a real record to catch attr access failures
    my $probe = $admin;
    $probe = $users[0] if !$probe && @users;
    if ($probe) {
        my $name = $probe->key;
        for my $prop (qw(PasswordSet PasswordAge FirstName LastName)) {
            my $val = eval { $probe->prop($prop) };
            if ($@) {
                check("prop('$prop') on '$name'", 0, "exception: $@");
            } else {
                check("prop('$prop') on '$name'", 1, "=> " . (defined $val ? "'$val'" : 'undef'));
            }
        }
    } else {
        skip("property probe", "no account record available to probe");
    }
};
if ($@) {
    # if the whole eval failed it means the module itself died on load/use
    check("AccountsDB load/open", 0, "exception: $@");
}
print "\n";

# ---------------------------------------------------------------------------
# 3. Direct LDAP probe (optional, best-effort)
#    Lets us tell whether the underlying LDAP directory itself is reachable.
# ---------------------------------------------------------------------------
print "-- 3. Direct LDAP directory probe --\n";

my $ldap_host = '127.0.0.1';
my $ldap_port = 389;

# try to discover host/port from the config db (ldap service)
eval {
    if ($cdb_ok) {
        require esmith::ConfigDB::UTF8;
        my $cdb = esmith::ConfigDB::UTF8->open();
        if ($cdb) {
            my $svc = $cdb->get('ldap');
            if ($svc) {
                my $h = $svc->prop('Hostname');
                my $p = $svc->prop('Port');
                $ldap_host = $h if defined $h && length $h;
                $ldap_port = $p if defined $p && $p =~ /^\d+$/;
            }
        }
    }
};
if ($@) {
    skip("LDAP config discovery", "exception: $@");
}
print "        probing $ldap_host:$ldap_port\n";

# (a) TCP connect
my $conn_ok = 0;
eval {
    require IO::Socket::INET;
    my $sock = IO::Socket::INET->new(
        PeerAddr => $ldap_host,
        PeerPort => $ldap_port,
        Proto    => 'tcp',
        Timeout  => 5,
    );
    $conn_ok = defined $sock;
    close $sock if $sock;
};
if ($@) {
    check("TCP connect to $ldap_host:$ldap_port", 0, "exception: $@");
} else {
    check("TCP connect to $ldap_host:$ldap_port", $conn_ok,
          $conn_ok ? "connected" : "connection refused / unreachable");
}

# (b) LDAP bind + search with Net::LDAP if available
eval {
    require Net::LDAP;
    my $ldap = Net::LDAP->new($ldap_host, port => $ldap_port, timeout => 5);
    if (!$ldap) {
        check("Net::LDAP connect to $ldap_host:$ldap_port", 0, "failed to connect");
        return;
    }
    check("Net::LDAP connect to $ldap_host:$ldap_port", 1, "connected");

    my $mech = $ldap->bind;
    if ($mech->code) {
        check("LDAP anonymous bind", 0, "bind error code " . $mech->code . ": " . $mech->error);
    } else {
        check("LDAP anonymous bind", 1, "bind ok");
    }

    # find a sensible base DN
    my $base = '';
    eval {
        if ($cdb_ok) {
            require esmith::ConfigDB::UTF8;
            my $cdb = esmith::ConfigDB::UTF8->open();
            if ($cdb) {
                my $svc = $cdb->get('ldap');
                $base = $svc->prop('DirectoryBase') if $svc && $svc->prop('DirectoryBase');
            }
        }
    };
    if (!$base) {
        my $sr = $ldap->search(base => '', scope => 'base', filter => '(objectClass=*)', attrs => ['namingContexts']);
        if (!$sr->code && $sr->count) {
            my $entry = $sr->entry(0);
            my ($nc) = $entry->get_value('namingContexts');
            $base = $nc if $nc;
        }
    }

    if (!$base) {
        skip("LDAP search", "could not determine base DN");
    } else {
        print "        using base DN: $base\n";
        my $sr = $ldap->search(base => $base, scope => 'sub', filter => '(objectClass=*)');
        if ($sr->code) {
            check("LDAP search under '$base'", 0, "search error code " . $sr->code . ": " . $sr->error);
        } else {
            check("LDAP search under '$base'", 1, "search ok, " . $sr->count . " entr(ies)");
        }
    }
    $ldap->unbind;
};
if ($@) {
    if ($@ =~ /Can't locate Net\/LDAP\.pm/) {
        skip("Net::LDAP probe", "Net::LDAP module not installed (install perl-Net-LDAP for this section)");
    } else {
        check("Net::LDAP probe", 0, "exception: $@");
    }
}

print "\n";

# ---------------------------------------------------------------------------
# 4. ldapsearch CLI (fallback / cross-check)
# ---------------------------------------------------------------------------
print "-- 4. ldapsearch CLI cross-check --\n";
if (! -x '/usr/bin/ldapsearch') {
    skip("ldapsearch", "not installed");
} else {
    # grab a base DN from the server if we haven't already
    my $base = '';
    if (open my $fh, '-|', "/usr/bin/ldapsearch", "-x", "-H", "ldap://$ldap_host:$ldap_port",
                      "-s", "base", "-b", "", "namingContexts") {
        while (<$fh>) {
            if (/^namingContexts:\s*(.+)\s*$/) { $base = $1; last; }
        }
        close $fh;
    }
    $base = 'dc=local' unless $base;
    my $rc = system('/usr/bin/ldapsearch', '-x', '-H', "ldap://$ldap_host:$ldap_port",
                    '-b', $base, '(objectClass=*)');
    check("ldapsearch (exit $rc) under '$base'", $rc == 0,
          $rc == 0 ? "search ok" : "non-zero exit");
}
print "\n";

# ---------------------------------------------------------------------------
# 5. summary
# ---------------------------------------------------------------------------
print "== Summary ==";
if ($failures) {
    print "  $failures check(s) FAILED";
}
if ($skips) {
    print ", $skips skipped (modules/tools missing or not applicable)";
}
print "\n";

if ($failures) {
    print "RESULT: LDAP/AccountsDB is BROKEN ($failures failing check(s)).\n";
    exit 1;
} else {
    print "RESULT: LDAP/AccountsDB appears healthy.\n";
    exit 0;
}
