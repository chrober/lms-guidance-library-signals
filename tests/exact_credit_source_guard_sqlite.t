use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;

BEGIN {
    if (my $root = $ENV{BLISS_TEST_LMS_CPAN}) {
        require Config;
        my ($version) = $Config::Config{version} =~ /^(\d+\.\d+)/;
        unshift @INC, "$root/arch/$version/$Config::Config{archname}", "$root/arch/$version", $root;
    }
    eval { require DBI; require DBD::SQLite; 1 }
        or plan skip_all => 'DBI and DBD::SQLite are required';
}
require './LibrarySignals/ExactCreditSourceGuard.pm';
my $dir = tempdir(CLEANUP => 1);
my $path = File::Spec->catfile($dir, 'source.sqlite');
my $writer = DBI->connect('dbi:SQLite:dbname=' . $path, '', '', {RaiseError=>1, PrintError=>0});
$writer->do('PRAGMA journal_mode=WAL');
$writer->do('CREATE TABLE example (value INTEGER)');
my $guard = Plugins::LibrarySignals::ExactCreditSourceGuard->new([$path]);
ok($guard->is_current, 'a real SQLite observer begins current');
$writer->do('INSERT INTO example VALUES (1)');
ok(!$guard->is_current, 'a committed WAL update on another connection invalidates the observer');
$writer->disconnect;
done_testing();
