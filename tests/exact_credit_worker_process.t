use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Cwd qw(abs_path);
use Time::HiRes qw(time sleep);

BEGIN {
    push @INC, '/d/LMS/slimserver/CPAN' if -d '/d/LMS/slimserver/CPAN';
}
unless (eval { require Proc::Background; 1 }) {
    plan skip_all => 'Proc::Background is not installed';
}
require './LibrarySignals/ExactCreditIndexWorker.pm';
my $dir = tempdir(CLEANUP => 1);
my $output = File::Spec->catfile($dir, 'index.sqlite');
my $sources = {
    identities => {path => '/trusted/identities', sha256 => 'a' x 64},
    bliss => {path => '/trusted/bliss', sha256 => 'b' x 64},
    catalogue => {path => '/trusted/catalogue', sha256 => 'c' x 64},
};
my $cwd = abs_path('.');
chdir 'tests/fixtures' or die $!;
my $worker = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => $^X, sources => $sources, output => $output, directory => $dir,
);
chdir $cwd or die $!;
my $deadline = time() + 10;
my $result;
do { $result = $worker->poll; sleep 0.02 if $result->{state} eq 'running' } while $result->{state} eq 'running' && time() < $deadline;
is($result->{state}, 'completed', 'real child process is launched and observed without blocking');
is($result->{artifact}{sha256}, 'd' x 64, 'real child report is returned');
SKIP: {
    skip 'Windows cancellation deliberately lets the child finish', 2 if $^O eq 'MSWin32';
    my $slow_sources = { %$sources, identities => {path => '/trusted/slow', sha256 => 'a' x 64} };
    chdir 'tests/fixtures' or die $!;
    my $slow = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
        program => $^X, sources => $slow_sources, output => File::Spec->catfile($dir,'slow.sqlite'), directory => $dir,
    );
    chdir $cwd or die $!;
    ok($slow->cancel, 'real child can be cancelled without waiting');
    my $deadline = time() + 10;
    my $state;
    do { $state = $slow->poll; sleep 0.02 if $state->{state} eq 'cancelling' } while $state->{state} eq 'cancelling' && time() < $deadline;
    is($state->{state}, 'cancelled', 'cancelled child does not publish a usable artifact');
}
done_testing();
