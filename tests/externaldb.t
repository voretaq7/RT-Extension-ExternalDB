#!/usr/bin/env perl
# Tests for RT::Extension::ExternalDB against a real RT install, SQLite and
# (optionally) PostgreSQL.
#
#   RTPATH=/opt/rt6 prove -v t/externaldb.t
#
# PostgreSQL tests run when EXTDB_PG_DSN is set. Two connections are used:
#   EXTDB_PG_DSN / EXTDB_PG_USER / EXTDB_PG_PASS   a normal (reader) login
#   EXTDB_PG_OWNER_DSN / EXTDB_PG_OWNER_USER        a login that may write and
#                                                    terminate other backends
# e.g.
#   EXTDB_PG_DSN='dbi:Pg:dbname=sales;host=127.0.0.1;port=5433'
#   EXTDB_PG_USER=rt_reader EXTDB_PG_PASS=reader-secret
#   EXTDB_PG_OWNER_DSN='dbi:Pg:dbname=sales;host=/tmp;port=5433' EXTDB_PG_OWNER_USER=pgtest

use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use Time::HiRes qw(time);

my $rtpath = $ENV{RTPATH} || '/opt/rt';
use lib ();
lib->import( "$rtpath/local/lib", "$rtpath/lib", "$FindBin::Bin/../lib" );

binmode $_, ':encoding(UTF-8)' for \*STDOUT, \*STDERR, Test::More->builder->output, Test::More->builder->failure_output;

require RT;
RT::LoadConfig();
require RT::Extension::ExternalDB;    # registers %ExternalDatabases as a hash option
my $X = 'RT::Extension::ExternalDB';

# Removed by the parent only: forked children in the tests must not delete it.
my $dir = tempdir( CLEANUP => 0 );
my $parent_pid = $$;
END { File::Path::rmtree($dir) if $dir && $$ == $parent_pid }
use File::Path ();
{
    # a writable SQLite database
    require DBI;
    my $d = DBI->connect( "dbi:SQLite:dbname=$dir/ext.db", '', '', { RaiseError => 1 } );
    $d->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)');
    $d->do(q{INSERT INTO items (name) VALUES ('alpha'), ('beta')});
    $d->disconnect;
}

my $PG = $ENV{EXTDB_PG_DSN};
my %config = (
    lite    => { DSN => "dbi:SQLite:dbname=$dir/ext.db" },
    lite_ro => { DSN => "dbi:SQLite:dbname=$dir/ext.db", ReadOnly => 1 },
    lite_to => { DSN => "dbi:SQLite:dbname=$dir/ext.db", QueryTimeout => 1 },
    lite_oc => { DSN => "dbi:SQLite:dbname=$dir/ext.db", OnConnect => ['PRAGMA cache_size = 1234'] },
    lite_pi => { DSN => "dbi:SQLite:dbname=$dir/ext.db", PingInterval => 0 },
    example => { DSN => 'dbi:ExampleP:', QueryTimeout => 5, ReadOnly => 1 },
    $PG
    ? ( pg => {
            DSN          => $PG,
            User         => $ENV{EXTDB_PG_USER},
            Password     => $ENV{EXTDB_PG_PASS},
            QueryTimeout => 1,
        },
        pg_pi  => { DSN => $PG, User => $ENV{EXTDB_PG_USER}, Password => $ENV{EXTDB_PG_PASS}, PingInterval => 0 },
        pg_ro  => { DSN => $ENV{EXTDB_PG_OWNER_DSN}, User => $ENV{EXTDB_PG_OWNER_USER}, ReadOnly => 1 },
        pg_rw  => { DSN => $ENV{EXTDB_PG_OWNER_DSN}, User => $ENV{EXTDB_PG_OWNER_USER} },
        pg_oc  => { DSN => $PG, User => $ENV{EXTDB_PG_USER}, Password => $ENV{EXTDB_PG_PASS},
                    OnConnect => ['SET search_path = pg_catalog, public'] },
        badpw  => { DSN => $PG, User => $ENV{EXTDB_PG_USER}, Password => 'Wr0ng-Pa55word' },
      )
    : (),
);
RT->Config->Set( ExternalDatabases => %config );

RT::Init();

# Capture RT's log
our @LOG;
{
    package CaptureLog;
    use parent -norequire, 'Log::Dispatch::Output';
    sub new { my ( $c, %p ) = @_; my $s = bless {}, $c; $s->_basic_init(%p); $s }
    sub log_message { my ( $s, %p ) = @_; push @main::LOG, "$p{level}: $p{message}" }
}
RT->Logger->add( CaptureLog->new( name => 'capture', min_level => 'debug' ) );
sub logged { my $re = shift; return scalar grep { $_ =~ $re } @LOG }

# ------------------------------------------------------------------ basics
is_deeply [ $X->Names ], [ sort keys %config ], 'Names';

like eval { $X->dbh('nope'); 1 } ? '' : $@, qr/No external database named 'nope'/, 'unknown name dies';

my $lite = $X->dbh('lite');
isa_ok $lite, 'DBI::db';
is $X->dbh('lite'), $lite, 'same handle on the next call';
is_deeply $lite->selectcol_arrayref('SELECT name FROM items ORDER BY id'), [qw(alpha beta)], 'query';
ok $lite->{RaiseError} && !$lite->{PrintError} && $lite->{AutoCommit} && $lite->{AutoInactiveDestroy}, 'default attributes';

my ($u) = $lite->selectrow_array(q{SELECT 'Zürich ✓'});
ok utf8::is_utf8($u) && length($u) == 8, 'SQLite returns characters (UTF-8)';

# ------------------------------------------------------------------ ReadOnly
ok !eval { $X->dbh('lite_ro')->do(q{INSERT INTO items (name) VALUES ('x')}); 1 }, 'SQLite ReadOnly refuses writes';
like $@, qr/readonly|read-only|query_only/i, '... with a read-only error';
is_deeply $X->dbh('lite_ro')->selectcol_arrayref('SELECT COUNT(*) FROM items'), [2], '... and reads work';

# ------------------------------------------------------------------ QueryTimeout (SQLite: in the driver)
{
    my $t0 = time;
    my $ok = eval {
        $X->dbh('lite_to')->selectrow_array(
            'WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100000000000) SELECT COUNT(*) FROM c');
        1;
    };
    my $took = time - $t0;
    ok !$ok, 'SQLite QueryTimeout stops a long query';
    like $@, qr/interrupt/i, '... with "interrupted"';
    ok $took >= 0.9 && $took < 3, sprintf( '... after about 1s (%.2fs)', $took );
    is_deeply $X->dbh('lite_to')->selectcol_arrayref('SELECT COUNT(*) FROM items'), [2], 'the next query runs normally';
    sleep 2;    # longer than the timeout since the last statement started
    is_deeply $X->dbh('lite_to')->selectcol_arrayref('SELECT COUNT(*) FROM items'), [2],
        'a statement is timed from its own start';
    ok eval { $X->dbh('lite_to')->do(q{SELECT 1}); 1 }, 'do() works with the timeout';
}

# ------------------------------------------------------------------ OnConnect
is_deeply $X->dbh('lite_oc')->selectcol_arrayref('PRAGMA cache_size'), [1234], 'OnConnect statements run';

# ------------------------------------------------------------------ unsupported driver
@LOG = ();
ok $X->dbh('example'), 'other drivers connect';
ok logged(qr/'example': QueryTimeout is not supported for DBD::ExampleP/), 'unsupported QueryTimeout logged';
ok logged(qr/'example': ReadOnly is not supported/), 'unsupported ReadOnly logged';

# ------------------------------------------------------------------ reconnect (SQLite: closed handle)
{
    @LOG = ();
    my $h = $X->dbh('lite');
    $h->disconnect;
    is $X->dbh('lite'), $h, 'same request: no ping, same handle (as RT)';
    $X->EndRequest;
    my $h2 = $X->dbh('lite');
    isnt $h2, $h, 'next request: dead handle replaced';
    ok logged(qr/'lite': connection lost, reconnecting/), '... and logged';
    is_deeply $h2->selectcol_arrayref('SELECT COUNT(*) FROM items'), [2], '... new handle works';

    my $p = $X->dbh('lite_pi');
    $p->disconnect;
    isnt $X->dbh('lite_pi'), $p, 'PingInterval 0 (outside the web server): checked on every call';
}

# ------------------------------------------------------------------ fork
{
    my $parent = $X->dbh('lite');
    pipe my $r, my $w or die;
    my $pid = fork // die "fork: $!";
    if ( !$pid ) {
        close $r;
        my $child = $X->dbh('lite');
        my $n = $child->selectrow_array('SELECT COUNT(*) FROM items');
        print {$w} ( "$child" ne "$parent" ? 'new' : 'inherited' ), " $n\n";
        close $w;
        exit 0;    # destroys the inherited handle in the child
    }
    close $w;
    my $line = <$r>;
    waitpid $pid, 0;
    like $line, qr/^new 2$/, 'SQLite: a child process opens its own connection';
    is $X->dbh('lite'), $parent, 'parent keeps its handle';
    is_deeply $parent->selectcol_arrayref('SELECT COUNT(*) FROM items'), [2], 'parent handle still works after the child exits';
}

# ------------------------------------------------------------------ open transaction at the end of a request
{
    @LOG = ();
    my $h = $X->dbh('lite');
    $h->begin_work;
    $h->do(q{INSERT INTO items (name) VALUES ('uncommitted')});
    RT::Interface::Web::Handler->CleanupRequest;    # what RT runs after each request
    ok $h->{AutoCommit}, 'RT request cleanup rolled back the open transaction';
    is_deeply $X->dbh('lite')->selectcol_arrayref(q{SELECT COUNT(*) FROM items WHERE name = 'uncommitted'}), [0], '... the row is gone';
    ok logged(qr/^critical: External database 'lite': transaction not committed/), '... logged as critical';
}

# ------------------------------------------------------------------ configuration display / checks
{
    my $root = RT::User->new( RT->SystemUser );
    $root->Load('root');
    RT->Config->Set( ExternalDatabases => %config,
        dsnpw => { DSN => 'dbi:Pg:dbname=x;password=InDsnSecret', Password => 'Pa55' } );
    my $shown = RT->Config->GetObfuscated( 'ExternalDatabases', $root );
    is $shown->{dsnpw}{Password}, 'Password not printed', 'password hidden in System Configuration';
    unlike $shown->{dsnpw}{DSN}, qr/InDsnSecret/, 'password= in the DSN hidden too';
    is( RT->Config->Get('ExternalDatabases')->{dsnpw}{Password}, 'Pa55', 'real value unchanged' );

    @LOG = ();
    RT->Config->Set( ExternalDatabases =>
        nodsn => { User => 'x' },
        nodrv => { DSN => 'dbi:NoSuchDriverXYZ:db' },
        typo  => { DSN => "dbi:SQLite:dbname=$dir/ext.db", Timeout => 5, OnConnect => 'SET x' },
    );
    RT->Config->PostLoadCheck;
    ok logged(qr/'nodsn': no DSN/), 'startup check: missing DSN';
    ok logged(qr/'nodrv': DBD::NoSuchDriverXYZ is not installed/), 'startup check: missing driver';
    ok logged(qr/'typo': unknown setting 'Timeout'/), 'startup check: unknown setting';
    ok logged(qr/'typo': OnConnect must be an arrayref/), 'startup check: OnConnect type';
    RT->Config->Set( ExternalDatabases => %config );
}

# ------------------------------------------------------------------ PostgreSQL
SKIP: {
    skip 'set EXTDB_PG_DSN for the PostgreSQL tests', 1 unless $PG;

    # AutoInactiveDestroy: without it, a forked child exiting would close this connection
    my $admin = DBI->connect( $ENV{EXTDB_PG_OWNER_DSN}, $ENV{EXTDB_PG_OWNER_USER}, '', { RaiseError => 1, AutoCommit => 1, AutoInactiveDestroy => 1 } );
    my $pg = $X->dbh('pg');
    my $backend = $pg->{pg_pid};
    ok $backend, "Pg: connected (backend $backend)";
    is $X->dbh('pg'), $pg, 'Pg: same handle on the next call';
    my ($u) = $pg->selectrow_array(q{SELECT 'Zürich ✓'});
    ok utf8::is_utf8($u) && length($u) == 8, 'Pg returns characters (UTF-8)';
    is $pg->selectrow_array('SHOW statement_timeout'), '1s', 'Pg: QueryTimeout sets statement_timeout';

    my $t0 = time;
    ok !eval { $pg->do('SELECT pg_sleep(3)'); 1 }, 'Pg: long statement cancelled';
    like $@, qr/statement timeout/, '... by the statement timeout';
    ok time - $t0 < 2, sprintf( '... after about 1s (%.2fs)', time - $t0 );
    is $pg->selectrow_array('SELECT 1'), 1, 'Pg: connection usable afterwards';

    # ReadOnly
    is $X->dbh('pg_ro')->selectrow_array('SHOW default_transaction_read_only'), 'on', 'Pg: ReadOnly session';
    ok !eval { $X->dbh('pg_ro')->do(q{INSERT INTO sales (sold_on, region, product_line, amount) VALUES (CURRENT_DATE, 'X', 'Y', 1)}); 1 },
        'Pg: ReadOnly refuses writes (even for a user who may write)';
    like $@, qr/read-only transaction/, '... read-only error';

    # OnConnect
    like $X->dbh('pg_oc')->selectrow_array('SHOW search_path'), qr/^pg_catalog, public$/, 'Pg: OnConnect';

    # Bad password: error logged, password not in the log or the exception
    @LOG = ();
    ok !eval { $X->dbh('badpw'); 1 }, 'Pg: bad password dies';
    like $@, qr/Could not connect to external database 'badpw'/, '... with a generic message';
    ok logged(qr/'badpw': could not connect: .*password authentication failed/), '... reason logged';
    ok !grep( /Wr0ng-Pa55word/, @LOG, $@ ), '... password not in the log or the error';

    # The database drops the connection
    @LOG = ();
    $admin->do( 'SELECT pg_terminate_backend(?)', undef, $backend );
    sleep 1;
    $X->EndRequest;
    my $pg2 = $X->dbh('pg');
    isnt $pg2->{pg_pid}, $backend, 'Pg: terminated connection replaced on the next request';
    is $pg2->selectrow_array('SELECT COUNT(*) > 0 FROM sales'), 1, '... and works';
    ok logged(qr/'pg': connection lost, reconnecting/), '... logged';

    my $pi = $X->dbh('pg_pi');
    $admin->do( 'SELECT pg_terminate_backend(?)', undef, $pi->{pg_pid} );
    sleep 1;
    isnt $X->dbh('pg_pi')->{pg_pid}, $pi->{pg_pid}, 'Pg: PingInterval 0 reconnects without a request boundary';

    # Fork: the child must not use (or close) the parent's connection
    $backend = $pg2->{pg_pid};
    pipe my $r, my $w or die;
    my $pid = fork // die;
    if ( !$pid ) {
        close $r;
        my $child = $X->dbh('pg');
        print {$w} $child->{pg_pid}, ' ', $child->selectrow_array('SELECT 1'), "\n";
        close $w;
        exit 0;
    }
    close $w;
    my ( $child_backend, $one ) = split ' ', scalar <$r>;
    waitpid $pid, 0;
    ok $child_backend && $child_backend != $backend && $one == 1, "Pg: child got its own connection ($child_backend, parent $backend)";
    is $X->dbh('pg')->{pg_pid}, $backend, 'Pg: parent kept its connection';
    is $X->dbh('pg')->selectrow_array('SELECT 2'), 2, 'Pg: parent connection still works after the child exits';
    sleep 1;
    is $admin->selectrow_array( 'SELECT COUNT(*) FROM pg_stat_activity WHERE pid = ?', undef, $child_backend ), 0,
        "Pg: child's connection closed when the child exited";

    # Open transaction at the end of a request
    @LOG = ();
    my $rw = $X->dbh('pg_rw');
    $rw->do('CREATE TEMP TABLE IF NOT EXISTS t (n int)');
    $rw->begin_work;
    $rw->do('INSERT INTO t VALUES (1)');
    RT::Interface::Web::Handler->CleanupRequest;
    ok $rw->{AutoCommit} && $rw->selectrow_array('SELECT COUNT(*) FROM t') == 0, 'Pg: open transaction rolled back by RT request cleanup';
    ok logged(qr/'pg_rw': transaction not committed/), '... logged';

    # Disconnect
    my $b = $X->dbh('pg')->{pg_pid};
    $X->DisconnectAll;
    sleep 1;
    is $admin->selectrow_array( 'SELECT COUNT(*) FROM pg_stat_activity WHERE pid = ?', undef, $b ), 0, 'DisconnectAll closes connections';
    isnt $X->dbh('pg')->{pg_pid}, $b, '... and dbh reconnects afterwards';
}

done_testing;
