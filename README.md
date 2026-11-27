# RT-Extension-ExternalDB

Named external database connections for RT 6. They are configured in
`RT_SiteConfig.pm`, and RT manages them the way it manages its own
database connection. Tested on RT 6.0.4 with PostgreSQL 16 and SQLite.

```perl
my $dbh = RT::Extension::ExternalDB->dbh('sales');
my $rows = $dbh->selectall_arrayref('SELECT region, SUM(amount) AS total FROM sales GROUP BY region',
                                    { Slice => {} });
```

`dbh` returns a plain DBI handle, separate from RT's own `$RT::Handle`.
Use it from Mason components, Helpers, scrips or other extensions.

## What "managed like RT's database" means

| RT's own database | ExternalDB |
|---|---|
| One connection per server process, kept open | Same. Opened on first use, so never in the parent before it forks |
| `rt-server` closes the connection before forking | A process never uses or closes a connection it inherited across a fork (`AutoInactiveDestroy`, plus a process-id check) |
| `ping` at the start of each request, reconnect if dropped | `ping` on first use in each request, reconnect if dropped. Outside the web server, e.g. rt-crontool: every `PingInterval` seconds |
| `$DatabaseQueryTimeout` | `QueryTimeout`, per database |
| UTF-8 session setup | UTF-8 driver defaults (`pg_enable_utf8`, `mysql_enable_utf8mb4` / `SET NAMES`, `sqlite_unicode`) |
| Open transaction rolled back and logged at the end of a request | Same, for web and REST2 requests |
| `$DatabasePassword` hidden on the System Configuration page | Passwords (and `password=` in a DSN) hidden |

There's no connection pool here, and RT has none either: each process has
one connection. With RT's default 10 workers, expect up to 10 connections
per database. For real pooling, point the DSN at pgbouncer or similar.

## Install

```
RTPATH=/opt/rt6 perl Makefile.PL     # RTPATH defaults to /opt/rt
make
make install
```

`RT_SiteConfig.pm`:

```perl
Plugin('RT::Extension::ExternalDB');

Set(%ExternalDatabases,
    sales => {
        DSN          => 'dbi:Pg:dbname=sales;host=db.example.com;port=5432;application_name=rt',
        User         => 'rt_reader',
        Password     => 'secret',
        QueryTimeout => 30,          # seconds per statement; 0/unset = no limit
        ReadOnly     => 1,           # the database refuses writes in this session
        # OnConnect  => [ 'SET search_path = reporting, public' ],
        # Attributes => { pg_server_prepare => 0 },   # extra/overriding DBI attributes
        # PingInterval => 60,        # outside the web server; seconds
    },
    # inventory => { DSN => 'dbi:mysql:database=inv;host=...', ... },
);
```

Restart RT. Connecting needs the DBD driver for your database installed
(`DBD::Pg` for PostgreSQL; RT on PostgreSQL already has it).

Settings are checked when RT starts. RT's log reports:
- a missing DSN;
- a DBD driver that isn't installed;
- unknown setting names;
- wrong types for `OnConnect` and `Attributes`.

Nothing connects at startup.

## Settings

- **DSN** (required): DBI data source. Connection options such as
  `sslmode=require` go here. On PostgreSQL, `application_name=rt` makes
  RT's connections easy to find in `pg_stat_activity`.
- **User**, **Password**
- **QueryTimeout**: seconds a single statement may run.
  - PostgreSQL: `SET statement_timeout`.
  - MySQL: `max_execution_time`; MariaDB: `max_statement_time`.
  - SQLite: enforced in the driver.
  - Other drivers: not supported, and a warning is logged once.
- **ReadOnly**: a read-only session.
  - PostgreSQL: `default_transaction_read_only = on`.
  - MySQL/MariaDB: `SET SESSION TRANSACTION READ ONLY`.
  - SQLite: `PRAGMA query_only`.

  A database user with only `SELECT` rights is still the real protection.
- **OnConnect**: SQL statements run after every connect.
- **Attributes**: DBI attributes. They override the defaults: `RaiseError
  => 1`, `PrintError => 0`, `AutoCommit => 1`, `AutoInactiveDestroy => 1`,
  plus the UTF-8 setting for the driver.
- **PingInterval**: outside the web server only, how often a handle is
  checked before reuse (default 60 seconds).

## API

- `RT::Extension::ExternalDB->dbh($name)`: the handle. Dies if `$name`
  isn't configured or the database can't be reached. The exception says
  only "Could not connect to external database 'sales'"; the reason goes
  to RT's log, with the password removed.
- `->Names`: the configured names.
- `->Disconnect($name)`, `->DisconnectAll`: close connections in this
  process. The next `dbh` call reconnects.

## Notes

- **The ping happens once per request,** on first use, as in RT. If the
  database drops the connection in the middle of a request, that request's
  next query fails, and the following request reconnects.
- **Transactions:** use `begin_work` and `commit`/`rollback`. A
  transaction still open when the request ends is rolled back, and a
  critical message is logged.
- **Errors:** with `RaiseError`, query errors die. Catch them where you
  can show a message, as the chart example's Helper does.
- **Other connections:** a DBI handle you open yourself in RT code doesn't
  get any of this. In particular, without `AutoInactiveDestroy`, a forked
  child that exits closes the parent's connection. The tests hit exactly
  that with their own admin connection.

# AI

This extension was coded with assistance from Claude & manually reviewed.
