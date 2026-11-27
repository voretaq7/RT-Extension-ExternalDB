#!/usr/bin/env perl
#
# Plain ExtUtils::MakeMaker installer (core Perl; no Module::Install needed).
#
#   perl Makefile.PL            # RT in $RTPATH, or /opt/rt if RTPATH is unset
#   RTPATH=/opt/rt6 perl Makefile.PL
#   make
#   make install                # supports DESTDIR=... for staging/packaging
#   make uninstall
#
# Installs lib/ into RT's local plugin directory
# ($LocalPluginPath from RT::Generated, normally $RTPATH/local/plugins) as
# RT-Extension-ExternalDB/. Nothing is installed into Perl's own
# library directories.

use strict;
use warnings;
use ExtUtils::MakeMaker;
use File::Spec;

my $dist = 'RT-Extension-ExternalDB';

my $rtpath = $ENV{RTPATH} || '/opt/rt';
$rtpath =~ s{/+$}{};

my $generated = File::Spec->catfile( $rtpath, 'lib', 'RT', 'Generated.pm' );
die <<"EOT" unless -f $generated;

Can't find RT in '$rtpath' (no $generated).

Set RTPATH to your RT installation directory, for example:

    RTPATH=/opt/rt6 perl Makefile.PL

EOT

# Read RT's version and plugin path from RT::Generated. The file can't be
# loaded on its own (it relies on variables RT.pm declares), so parse the
# two simple assignments instead of executing it.
my %rt;
{
    open my $fh, '<', $generated or die "Can't read $generated: $!\n";
    while ( my $line = <$fh> ) {
        $rt{version} = $1
            if !defined $rt{version}
            && $line =~ /^\s*(?:our\s+)?\$VERSION\s*=\s*['"]([^'"]+)['"]/;
        $rt{localpluginpath} = $1
            if !defined $rt{localpluginpath}
            && $line =~ /^\s*(?:our\s+)?\$LocalPluginPath\s*=\s*['"]([^'"]*)['"]/;
    }
}

my ($rt_major) = ( $rt{version} // '' ) =~ /^(\d+)\./;
die "This extension requires RT 6.0 or later; '$rtpath' is RT "
    . ( $rt{version} // 'unknown' ) . ".\n"
    unless defined $rt_major && $rt_major >= 6;

# RT::Generated stores relative paths (e.g. 'local/plugins'); RT resolves
# them against its base directory at runtime, so do the same here.
my $plugin_root = $rt{localpluginpath} || File::Spec->catdir( 'local', 'plugins' );
$plugin_root = File::Spec->catdir( $rtpath, $plugin_root )
    unless File::Spec->file_name_is_absolute($plugin_root);
my $install_dir = File::Spec->catdir( $plugin_root, $dist );

print "Found RT $rt{version} in $rtpath\n";
print "Will install to $install_dir\n";

WriteMakefile(
    NAME             => 'RT::Extension::ExternalDB',
    DISTNAME         => $dist,
    VERSION_FROM     => 'lib/RT/Extension/ExternalDB.pm',
    ABSTRACT         => 'Named external database connections managed by RT',
    AUTHOR           => 'mikeg@bsd-box.net',
    LICENSE          => 'gpl_2',
    MIN_PERL_VERSION => '5.010',

    # The extension's files go to RT's plugin directory (see MY::install
    # below), never into Perl's library or man directories.
    PM        => {},
    MAN1PODS  => {},
    MAN3PODS  => {},
    EXE_FILES => [],

    macro => {
        RTPATH            => $rtpath,
        RT_PLUGIN_INSTALL => $install_dir,
    },

    clean     => { FILES => 'pm_to_blib' },
    realclean => { FILES => 'Makefile.old' },
);

package MY;

# Replace MakeMaker's install/uninstall targets with ones that copy the
# plugin tree. ExtUtils::Install is a core module; install() copies whole
# directory trees, and DESTDIR is honored through the paths passed in.
sub install {
    return <<'MAKE';
install :: all
	$(NOECHO) $(ABSPERLRUN) -MExtUtils::Install -e "install({ q[lib] => q[$(DESTDIR)$(RT_PLUGIN_INSTALL)/lib] }, 1, 0, 0)"
	$(NOECHO) $(ECHO) ""
	$(NOECHO) $(ECHO) "Installed to $(DESTDIR)$(RT_PLUGIN_INSTALL)"
	$(NOECHO) $(ECHO) ""
	$(NOECHO) $(ECHO) "Next steps:"
	$(NOECHO) $(ECHO) "  1. Add to $(RTPATH)/etc/RT_SiteConfig.pm:"
	$(NOECHO) $(ECHO) "       Plugin('RT::Extension::ExternalDB');"
	$(NOECHO) $(ECHO) "  2. Add %ExternalDatabases (see README.md)"
	$(NOECHO) $(ECHO) "  3. Restart your web server"

uninstall ::
	$(NOECHO) $(RM_RF) "$(DESTDIR)$(RT_PLUGIN_INSTALL)"
	$(NOECHO) $(ECHO) "Removed $(DESTDIR)$(RT_PLUGIN_INSTALL)"
	$(NOECHO) $(ECHO) "Remember to remove the Plugin() line from RT_SiteConfig.pm and restart."

MAKE
}

# The tests in t/ need a live RT and databases; see README.md.
sub test {
    return "test ::\n\t\$(NOECHO) \$(NOOP)\n\n";
}
