use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use JSON::PP qw(encode_json);

BEGIN {
    package Proc::Background;
    our @commands;
    our $next_result = { alive => 1, code => 0, signal => 0 };
    sub new {
        my ($class, $opts, @cmd) = @_;
        push @commands, \@cmd;
        return bless { %$next_result, stdout => $opts->{stdout}, stderr => $opts->{stderr} }, $class;
    }
    sub alive { $_[0]->{alive} }
    sub exit_code { $_[0]->{code} }
    sub exit_signal { $_[0]->{signal} }
    sub terminate { $_[0]->{alive}=0; 1 }
    $INC{'Proc/Background.pm'} = __FILE__;
}

require './LibrarySignals/ExactCreditIndexWorker.pm';
SKIP: {
    skip 'native waitpid test is Unix-only', 2 if $^O eq 'MSWin32';
    my $pid = fork();
    skip 'fork unavailable', 2 unless defined $pid;
    exit 7 if $pid == 0;
    my $process = bless { pid => $pid }, 'TestChild';
    my $result;
    for (1..200) {
        $result = Plugins::LibrarySignals::ExactCreditIndexWorker::_poll_process($process);
        last if $result->{state} ne 'running';
        select undef, undef, undef, 0.01;
    }
    is($result->{state}, 'failed', 'real nonzero child exit is reported as failure');
    my $again = Plugins::LibrarySignals::ExactCreditIndexWorker::_poll_process($process);
    is($again->{state}, 'failed', 'already-reaped child is never treated as success');
}
{ package TestChild; sub pid { $_[0]{pid} } }
my $process_state = { state => 'running' };
no warnings 'redefine';
local *Plugins::LibrarySignals::ExactCreditIndexWorker::_poll_process = sub { return $process_state };
my $ev_worker = bless {child_watcher=>bless({},'FakeWatcher')}, 'Plugins::LibrarySignals::ExactCreditIndexWorker';
is($ev_worker->_process_state->{state}, 'running', 'an EV child watcher does not call waitpid while awaiting its event');
$ev_worker->{child_status} = 0;
is($ev_worker->_process_state->{state}, 'completed', 'EV delivers a successful child exit status');
$ev_worker->{child_status} = 256;
is($ev_worker->_process_state->{state}, 'failed', 'EV delivers a failed child exit status');
my $dir = tempdir(CLEANUP => 1);
my $output = File::Spec->catfile($dir, 'index.sqlite');
my $sources = {
    identities => {path => '/trusted/identities.sqlite', sha256 => 'a' x 64},
    bliss => {path => '/trusted/bliss.sqlite', sha256 => 'b' x 64},
    catalogue => {path => '/trusted/catalogue.sqlite', sha256 => 'c' x 64},
};
my $worker = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => '/trusted/provider', sources => $sources, output => $output, directory => $dir,
);
is($worker->poll->{state}, 'running', 'poll never waits for an active builder');
is_deeply($Proc::Background::commands[0], [ '/trusted/provider', 'build-exact-credit-index',
    $sources->{identities}{path}, $sources->{identities}{sha256},
    $sources->{bliss}{path}, $sources->{bliss}{sha256},
    $sources->{catalogue}{path}, $sources->{catalogue}{sha256}, $output ],
    'launch uses the native argument-vector contract');
open my $file, '>', $output or die $!; print {$file} 'index'; close $file;
open my $stdout, '>', $worker->{stdout_path} or die $!; print {$stdout} encode_json({schema_version=>1,sha256=>'d' x 64}); close $stdout;
$process_state = { state => 'completed' };
my $finished = $worker->poll;
is($finished->{state}, 'completed', 'a successful builder with a valid report completes');
is($finished->{artifact}{sha256}, 'd' x 64, 'returns the native checksum for later verification');
my $failed = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => '/trusted/provider', sources => $sources, output => File::Spec->catfile($dir,'other.sqlite'), directory => $dir,
);
open my $error_file, '>', $failed->{stderr_path} or die $!; print {$error_file} 'snapshot changed'; close $error_file;
$process_state = { state => 'failed' };
my $failure = $failed->poll;
is($failure->{state}, 'failed', 'failed native process never exposes an index');
like($failure->{error}, qr/snapshot changed/, 'worker reports bounded native error context');
my $unknown = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => '/trusted/provider', sources => $sources, output => File::Spec->catfile($dir,'unknown.sqlite'), directory => $dir,
);
$process_state = { state => 'failed', error => 'Worker exit status is unavailable' };
is($unknown->poll->{state}, 'failed', 'unknown child exit status is never treated as success');
my $invalid = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => '/trusted/provider', sources => $sources, output => File::Spec->catfile($dir,'invalid.sqlite'), directory => $dir,
);
open my $invalid_index, '>', $invalid->{output} or die $!; print {$invalid_index} 'index'; close $invalid_index;
open my $invalid_report, '>', $invalid->{stdout_path} or die $!; print {$invalid_report} '{}'; close $invalid_report;
$process_state = { state => 'completed' };
is($invalid->poll->{state}, 'failed', 'a malformed success report is not exposed as an artifact');
my $cancelled = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
    program => '/trusted/provider', sources => $sources, output => File::Spec->catfile($dir,'cancelled.sqlite'), directory => $dir,
);
my $signals = 0;
{
    local *Plugins::LibrarySignals::ExactCreditIndexWorker::_signal_process = sub { $signals++; 1 };
    $process_state = { state => 'running' };
    ok($cancelled->cancel, 'cancellation is requested without waiting');
}
is($signals, 1, 'worker is signalled once');
$process_state = { state => 'running' };
is($cancelled->poll->{state}, 'cancelling', 'worker is still monitored while stopping');
$process_state = { state => 'completed' };
is($cancelled->poll->{state}, 'cancelled', 'a late success cannot expose a cancelled artifact');
is($cancelled->poll->{state}, 'cancelled', 'cancellation remains terminal');
my $snapshot_path = File::Spec->catfile($dir, 'catalogue-snapshot.sqlite');
my $snapshot = Plugins::LibrarySignals::ExactCreditIndexWorker->start_snapshot(
    program => '/trusted/provider', source => '/trusted/catalogue.sqlite', output => $snapshot_path,
    directory => $dir, kind => 'lms-catalogue-snapshot-v1',
);
is_deeply($Proc::Background::commands[-1], ['/trusted/provider', 'snapshot-exact-credit-source', 'catalogue', '/trusted/catalogue.sqlite', $snapshot_path],
    'snapshot preparation runs the compact native SQLite snapshot command asynchronously');
open my $snapshot_file, '>', $snapshot_path or die $!; print {$snapshot_file} 'snapshot'; close $snapshot_file;
open my $snapshot_report, '>', $snapshot->{stdout_path} or die $!; print {$snapshot_report} encode_json({schema_version=>1,sha256=>'e' x 64}); close $snapshot_report;
$process_state = { state => 'completed' };
is_deeply($snapshot->poll->{artifact}, {kind => 'lms-catalogue-snapshot-v1', path => $snapshot_path, sha256 => 'e' x 64},
    'completed snapshot returns a typed integrity-bound artifact');
done_testing();
