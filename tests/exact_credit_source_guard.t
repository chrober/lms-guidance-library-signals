use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;

BEGIN {
    package DBI;
    our %versions;
    sub connect {
        my ($class, $dsn) = @_;
        $dsn =~ s/^dbi:SQLite:dbname=//;
        return bless { path => $dsn }, 'GuardTestDB';
    }
    $INC{'DBI.pm'} = __FILE__;
    package GuardTestDB;
    sub selectrow_array { return $DBI::versions{$_[0]{path}} }
    sub disconnect { 1 }
}

require './LibrarySignals/ExactCreditSourceGuard.pm';
my $dir = tempdir(CLEANUP => 1);
my @paths = map { File::Spec->catfile($dir, $_) } qw(identity.sqlite bliss.sqlite catalogue.sqlite);
for my $path (@paths) {
    open my $fh, '>', $path or die $!; print {$fh} 'source'; close $fh;
    $DBI::versions{$path} = 1;
}
my $guard = Plugins::LibrarySignals::ExactCreditSourceGuard->new(\@paths);
ok($guard->is_current, 'unchanged sources remain current');
$DBI::versions{$paths[1]}++;
ok(!$guard->is_current, 'a committed change on a separate SQLite connection invalidates the guard');
$DBI::versions{$paths[1]}--;
ok(!$guard->is_current, 'invalidation is permanent even when the reported version returns to its old value');
my $replacement_guard = Plugins::LibrarySignals::ExactCreditSourceGuard->new(\@paths);
my $replacement = $paths[2] . '.new';
open my $fh, '>', $replacement or die $!; print {$fh} 'new source'; close $fh;
unlink $paths[2] or die $!;
rename $replacement, $paths[2] or die $!;
ok(!$replacement_guard->is_current, 'atomic replacement of a source invalidates its guard');
done_testing();
