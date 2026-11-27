package RT::Extension::ExternalDB;

use strict;
use warnings;

our $VERSION = '6.0.0';

use Carp ();
use DBI 1.614 ();    # AutoInactiveDestroy
use Time::HiRes ();

=head1 NAME

RT::Extension::ExternalDB - Named external database connections managed by RT

=head1 SYNOPSIS

In F<RT_SiteConfig.pm>:

    Plugin('RT::Extension::ExternalDB');

    Set(%ExternalDatabases,
        sales => {
            DSN          => 'dbi:Pg:dbname=sales;host=db.example.com',
            User         => 'rt_reader',
            Password     => 'secret',
            QueryTimeout => 30,     # seconds
            ReadOnly     => 1,
        },
    );

In code (Mason components, Helpers, scrips, extensions):

    my $dbh = RT::Extension::ExternalDB->dbh('sales');
    my $rows = $dbh->selectall_arrayref(
        'SELECT region, SUM(amount) AS total FROM sales GROUP BY region',
        { Slice => {} },
    );

=head1 DESCRIPTION

Gives RT code a DBI handle for each external database configured in
C<%ExternalDatabases>, managed the way RT manages its own database
connection:

=over

=item * One connection per RT server process, opened on first use and kept
open for the life of the process. A process never uses a connection it
inherited from its parent across a fork, and doesn't close it either.

=item * Checked with C<ping> at most once per web request (or every
C<PingInterval> seconds outside the web server, e.g. in rt-crontool), and
reopened if the database dropped it.

=item * A statement timeout (C<QueryTimeout>), like RT's
C<$DatabaseQueryTimeout>, and optionally read-only sessions.

=item * Any transaction left open at the end of a web or REST2 request is
rolled back and logged, as RT does for its own database.

=item * Passwords are not shown on Admin > Tools > System Configuration.

=back

There is no connection pool, as in RT itself: each server process has its
own connection. For pooling, point the DSN at a database-side pooler such
as pgbouncer.

The handles are plain DBI handles, separate from RT's own C<$RT::Handle>.

=head1 CONFIGURATION

C<%ExternalDatabases> maps a name to a hash of settings:

=over

=item DSN (required)

A DBI data source, e.g. C<dbi:Pg:dbname=sales;host=db;port=5432>,
C<dbi:mysql:database=sales;host=db>, C<dbi:SQLite:dbname=/path/file.db>.
Connection options such as C<sslmode=require> go here too.

=item User, Password

=item QueryTimeout

Seconds a single statement may run before the database cancels it.
PostgreSQL: C<statement_timeout>. MySQL: C<max_execution_time>; MariaDB:
C<max_statement_time>. SQLite: enforced in the driver. Other drivers: not
supported (a warning is logged). Unset or 0: no limit.

=item ReadOnly

1 makes the session read-only, so the database refuses writes.
PostgreSQL: C<default_transaction_read_only>; MySQL/MariaDB: C<SET SESSION
TRANSACTION READ ONLY>; SQLite: C<PRAGMA query_only>. A read-only database
user is still the stronger protection.

=item OnConnect

An arrayref of SQL statements run after each connect, e.g.
C<[ "SET search_path = reporting, public" ]>.

=item Attributes

Extra DBI attributes for C<connect>, overriding the defaults:
C<RaiseError =E<gt> 1>, C<PrintError =E<gt> 0>, C<AutoCommit =E<gt> 1>,
C<AutoInactiveDestroy =E<gt> 1>, plus UTF-8 settings for the driver
(C<pg_enable_utf8 =E<gt> -1>, C<mysql_enable_utf8mb4 =E<gt> 1>,
C<sqlite_unicode =E<gt> 1>).

=item PingInterval

Outside the web server, how many seconds a handle is used before it is
checked again. Default 60.

=back

=head1 METHODS

=cut

# name => { dbh, pid, request, checked_at, autocommit_config }
my %HANDLE;

# Advanced at the end of every web/REST2 request, so a handle is pinged at
# most once per request.
my $REQUEST = 1;

my %WARNED;

=head2 dbh NAME

Returns the DBI handle for NAME, connecting if needed. Dies if NAME isn't
configured or the database can't be reached; the reason is logged.

=cut

sub dbh {
    my ( $class, $name ) = @_;
    Carp::croak('Usage: RT::Extension::ExternalDB->dbh($name)') unless defined $name && length $name;

    my $config = $class->_Config($name)
        or Carp::croak("No external database named '$name' in %ExternalDatabases");

    my $h = $HANDLE{$name};

    # Inherited from the parent process across a fork: never use it, and
    # don't let its destruction close the parent's connection.
    if ( $h && $h->{pid} != $$ ) {
        $h->{dbh}{InactiveDestroy} = 1 if $h->{dbh};
        delete $HANDLE{$name};
        $h = undef;
    }

    if ($h) {
        my $interval = $config->{PingInterval} // 60;
        return $h->{dbh}
            if $h->{request} == $REQUEST && Time::HiRes::time() - $h->{checked_at} < $interval;

        if ( eval { $h->{dbh}->ping } ) {
            $h->{request}    = $REQUEST;
            $h->{checked_at} = Time::HiRes::time();
            return $h->{dbh};
        }
        RT->Logger->info("External database '$name': connection lost, reconnecting");
        eval { $h->{dbh}->disconnect };
        delete $HANDLE{$name};
    }

    return $class->_Connect( $name, $config );
}

=head2 Names

The configured database names.

=cut

sub Names {
    my $all = RT->Config->Get('ExternalDatabases') || {};
    return sort keys %$all;
}

=head2 Disconnect NAME

Closes NAME's connection in this process, if open. The next C<dbh> call
reconnects.

=cut

sub Disconnect {
    my ( $class, $name ) = @_;
    my $h = delete $HANDLE{$name} or return;
    if ( $h->{pid} == $$ ) {
        eval { $h->{dbh}->rollback unless $h->{dbh}{AutoCommit} };
        eval { $h->{dbh}->disconnect };
    }
    else {
        $h->{dbh}{InactiveDestroy} = 1;
    }
    return 1;
}

=head2 DisconnectAll

=cut

sub DisconnectAll {
    my $class = shift;
    $class->Disconnect($_) for keys %HANDLE;
    return 1;
}

=head2 EndRequest

Called after every web and REST2 request (from RT's request cleanup).
Rolls back transactions left open, and marks handles to be pinged on their
next use.

=cut

sub EndRequest {
    my $class = shift;
    $REQUEST++;
    for my $name ( sort keys %HANDLE ) {
        my $h = $HANDLE{$name};
        next unless $h->{pid} == $$ && $h->{dbh} && $h->{dbh}{Active};
        next if $h->{dbh}{AutoCommit};

        my $autocommit_off = defined $h->{autocommit_config} && !$h->{autocommit_config};
        RT->Logger->crit(
            "External database '$name': transaction not committed at the end of the request; rolled back")
            unless $autocommit_off;
        eval { $h->{dbh}->rollback };
        RT->Logger->error("External database '$name': rollback failed: $@") if $@;
    }
    return 1;
}

sub _Config {
    my ( $class, $name ) = @_;
    my $all = RT->Config->Get('ExternalDatabases') || {};
    my $config = $all->{$name};
    return ref $config eq 'HASH' ? $config : undef;
}

sub _Driver {
    my $dsn = shift // '';
    my ( undef, $driver ) = DBI->parse_dsn($dsn);
    return $driver // '';
}

my %DRIVER_DEFAULTS = (
    Pg     => { pg_enable_utf8       => -1 },
    mysql  => { mysql_enable_utf8mb4 => 1 },
    MariaDB => {},
    SQLite => { sqlite_unicode       => 1 },
);

sub _Connect {
    my ( $class, $name, $config ) = @_;

    my $driver = _Driver( $config->{DSN} );
    my %attr = (
        RaiseError          => 1,
        PrintError          => 0,
        AutoCommit          => 1,
        AutoInactiveDestroy => 1,
        %{ $DRIVER_DEFAULTS{$driver} || {} },
        %{ $config->{Attributes} || {} },
    );

    my $dbh = eval { DBI->connect( $config->{DSN}, $config->{User}, $config->{Password}, \%attr ) };
    if ( !$dbh ) {
        my $error = $@ || $DBI::errstr || 'unknown error';
        $error = _Scrub( $error, $config );
        RT->Logger->error("External database '$name': could not connect: $error");
        Carp::croak("Could not connect to external database '$name'");
    }

    my $ok = eval { $class->_SetupSession( $name, $dbh, $driver, $config ); 1 };
    if ( !$ok ) {
        my $error = _Scrub( $@, $config );
        eval { $dbh->disconnect };
        RT->Logger->error("External database '$name': session setup failed: $error");
        Carp::croak("Could not set up the connection to external database '$name'");
    }

    $HANDLE{$name} = {
        dbh               => $dbh,
        pid               => $$,
        request           => $REQUEST,
        checked_at        => Time::HiRes::time(),
        autocommit_config => ( $config->{Attributes} || {} )->{AutoCommit},
    };
    RT->Logger->debug("External database '$name': connected (process $$)");
    return $dbh;
}

sub _Scrub {
    my ( $text, $config ) = @_;
    $text //= '';
    $text =~ s/\Q$config->{Password}\E/********/g if defined $config->{Password} && length $config->{Password};
    $text =~ s/\s+at \S+ line \d+\.?\s*\z//;
    return $text;
}

sub _SetupSession {
    my ( $class, $name, $dbh, $driver, $config ) = @_;

    my $timeout = $config->{QueryTimeout};
    $timeout = undef unless defined $timeout && $timeout =~ /^\d+(?:\.\d+)?$/ && $timeout > 0;
    my $readonly = $config->{ReadOnly};

    if ( $driver eq 'Pg' ) {
        $dbh->do( 'SET statement_timeout = ' . int( $timeout * 1000 ) ) if $timeout;
        $dbh->do('SET default_transaction_read_only = on') if $readonly;
    }
    elsif ( $driver eq 'mysql' || $driver eq 'MariaDB' ) {
        $dbh->do("SET NAMES 'utf8mb4'");
        if ($timeout) {
            my ($version) = $dbh->selectrow_array('SELECT VERSION()');
            if ( ( $version // '' ) =~ /mariadb/i ) {
                $dbh->do("SET max_statement_time = $timeout");
            }
            else {
                $dbh->do( 'SET max_execution_time = ' . int( $timeout * 1000 ) );
            }
        }
        $dbh->do('SET SESSION TRANSACTION READ ONLY') if $readonly;
    }
    elsif ( $driver eq 'SQLite' ) {
        $dbh->do('PRAGMA query_only = ON') if $readonly;
        _SQLiteTimeout( $dbh, $timeout ) if $timeout;
    }
    else {
        for ( [ QueryTimeout => $timeout ], [ ReadOnly => $readonly ] ) {
            next unless $_->[1];
            RT->Logger->warning("External database '$name': $_->[0] is not supported for DBD::$driver; ignored")
                unless $WARNED{"$name/$_->[0]"}++;
        }
    }

    for my $sql ( @{ $config->{OnConnect} || [] } ) {
        $dbh->do($sql);
    }
    return 1;
}

# SQLite has no server-side statement timeout. SQLite's trace hook marks
# the start of each statement; its progress handler, called regularly while
# a statement runs, aborts it ("interrupted") once it has run longer than
# the timeout.
sub _SQLiteTimeout {
    my ( $dbh, $timeout ) = @_;
    my $started;
    $dbh->sqlite_trace( sub { $started = Time::HiRes::time(); return } );
    $dbh->sqlite_progress_handler(
        1000,
        sub { defined $started && Time::HiRes::time() - $started > $timeout ? 1 : 0 }
    );
    return 1;
}

# ---------------------------------------------------------------------------
# Configuration: hide passwords in the admin UI, check settings at startup.

RT->Config->RegisterPluginConfig(
    Plugin  => 'ExternalDB',
    Content => [ { Name => 'ExternalDatabases' } ],
    Meta    => {
        ExternalDatabases => {
            Type          => 'HASH',
            Immutable     => 1,
            Obfuscate     => sub {
                my ( $config, $value, $user ) = @_;
                return $value unless ref $value eq 'HASH';
                for my $db ( values %$value ) {
                    next unless ref $db eq 'HASH';
                    $db->{Password} = $user->loc('Password not printed') if exists $db->{Password};
                    $db->{DSN} =~ s/(password\s*=\s*)[^;]*/$1********/gi if defined $db->{DSN};
                }
                return $value;
            },
            PostLoadCheck => sub {
                my $self  = shift;
                my $value = $self->Get('ExternalDatabases');    # scalar context: the hashref
                return unless defined $value;
                if ( ref $value ne 'HASH' ) {
                    RT->Logger->error('%ExternalDatabases must be a hash of name => { DSN => ..., ... }');
                    return;
                }
                for my $name ( sort keys %$value ) {
                    my $db = $value->{$name};
                    if ( ref $db ne 'HASH' || !$db->{DSN} ) {
                        RT->Logger->error("External database '$name': no DSN in %ExternalDatabases");
                        next;
                    }
                    my $driver = _Driver( $db->{DSN} );
                    if ( !$driver ) {
                        RT->Logger->error("External database '$name': can't parse DSN '$db->{DSN}'");
                    }
                    elsif ( !eval { DBI->install_driver($driver); 1 } ) {
                        RT->Logger->error("External database '$name': DBD::$driver is not installed");
                    }
                    for my $key ( sort keys %$db ) {
                        next if $key =~ /^(?:DSN|User|Password|QueryTimeout|ReadOnly|OnConnect|Attributes|PingInterval)$/;
                        RT->Logger->warning("External database '$name': unknown setting '$key'");
                    }
                    RT->Logger->error("External database '$name': OnConnect must be an arrayref")
                        if defined $db->{OnConnect} && ref $db->{OnConnect} ne 'ARRAY';
                    RT->Logger->error("External database '$name': Attributes must be a hashref")
                        if defined $db->{Attributes} && ref $db->{Attributes} ne 'HASH';
                }
            },
        },
    },
);

# ---------------------------------------------------------------------------
# Run EndRequest after every web and REST2 request, alongside RT's own
# cleanup of its database handle (RT::Interface::Web::Handler::CleanupRequest).

if ( eval { require RT::Interface::Web::Handler; 1 } ) {
    my $orig = RT::Interface::Web::Handler->can('CleanupRequest');
    no warnings qw(redefine once);
    *RT::Interface::Web::Handler::CleanupRequest = sub {
        eval { __PACKAGE__->EndRequest };
        RT->Logger->error("RT::Extension::ExternalDB EndRequest failed: $@") if $@;
        goto &$orig;
    };
}

=head1 AUTHOR

mikeg@bsd-box.net

=head1 LICENSE

GPL version 2.

=cut

1;
