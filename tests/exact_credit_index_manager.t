use strict;
use warnings;
use Test::More;

BEGIN {
    package Slim::Utils::Timers;
    our @scheduled;
    our $killed_callback;
    sub setTimer { push @scheduled, [@_] }
    sub killTimers { $killed_callback = $_[1]; @scheduled = () }
    $INC{'Slim/Utils/Timers.pm'} = __FILE__;

    package Plugins::LibrarySignals::ExactCreditIndexWorker;
    our @started;
    sub start { my ($class, %args) = @_; my $worker = bless { state => 'running', args => \%args }, 'TestIndexWorker'; push @started, $worker; $worker }
    sub start_snapshot { my ($class, %args) = @_; my $worker = bless { state => 'running', args => \%args, snapshot => 1 }, 'TestIndexWorker'; push @started, $worker; $worker }
    $INC{'Plugins/LibrarySignals/ExactCreditIndexWorker.pm'} = __FILE__;
    package TestIndexWorker;
    sub poll { die "worker polling failed\n" if $_[0]->{throw}; return $_[0]->{result} || {state => $_[0]->{state}} }
    sub cancel { $_[0]->{cancelled} = 1; 1 }

    package Plugins::LibrarySignals::ExactCreditSourceGuard;
    our @created;
    sub new { my ($class, $paths) = @_; my $guard = bless { paths => $paths, current => 1 }, $class; push @created, $guard; return $guard }
    sub is_current { $_[0]{current} }
    $INC{'Plugins/LibrarySignals/ExactCreditSourceGuard.pm'} = __FILE__;
    package Plugins::LibrarySignals::ExactCreditArtifactLease;
    sub new { bless { guard => $_[1], files => [] }, $_[0] }
    sub add { push @{$_[0]{files}}, $_[1]; 1 }
    $INC{'Plugins/LibrarySignals/ExactCreditArtifactLease.pm'} = __FILE__;
}

require './LibrarySignals/ExactCreditIndexManager.pm';
my $current = 1;
my $manager = Plugins::LibrarySignals::ExactCreditIndexManager->new;
my $sources = {
    identities => {path => '/private/identity', sha256 => 'a' x 64},
    bliss => {path => '/private/bliss', sha256 => 'b' x 64},
    catalogue => {path => '/private/catalogue', sha256 => 'c' x 64},
};
my %request = (sources => $sources, is_current => sub { $current }, program => '/private/native',
    directory => '/private/cache', output => '/private/cache/index', source_guard => bless({}, 'PinnedSnapshots'));
is($manager->request(%request)->{state}, 'pending', 'first request starts background preparation');
is($manager->request(%request)->{state}, 'pending', 'a matching request coalesces');
is(scalar @Plugins::LibrarySignals::ExactCreditIndexWorker::started, 1, 'only one child is launched');
is(scalar @Slim::Utils::Timers::scheduled, 1, 'polling is scheduled only while work is active');
my $worker = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[0];
$worker->{result} = {state => 'completed', artifact => {kind => 'exact-credit-index-v1', path => '/private/cache/index', sha256 => 'd' x 64}};
$manager->_tick;
my $ready = $manager->request(%request);
is($ready->{state}, 'ready', 'completed current index is reusable');
is($ready->{source_guard}, $request{source_guard}, 'ready result pins source snapshots during scoring');
is_deeply($ready->{sources}, $sources, 'ready result includes the bound source descriptors');
ok($ready->{is_current}->(), 'ready result exposes the live generation check for post-score validation');
$current = 0;
is($manager->request(%request)->{state}, 'unavailable', 'stale source invalidates the cached index');
ok(!defined($manager->{ready}), 'stale index is not retained as usable');
$current = 1;
is($manager->request(%request)->{state}, 'pending', 'a fresh request starts another build');
$current = 0;
$Plugins::LibrarySignals::ExactCreditIndexWorker::started[1]{result} = {state => 'completed', artifact => {kind=>'exact-credit-index-v1',path=>'/private/cache/index',sha256=>'e' x 64}};
$manager->_tick;
ok(!defined($manager->{ready}), 'a source change while building discards the result');
$current = 1;
$manager->request(%request);
my $active = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[2];
$manager->shutdown;
ok($active->{cancelled}, 'shutdown cancels an active builder');
ok(ref($Slim::Utils::Timers::killed_callback) eq 'CODE', 'shutdown removes the scheduled timer using its callback identity');
is(scalar @Slim::Utils::Timers::scheduled, 1, 'shutdown keeps polling only until cancellation is reaped');
$active->{result} = {state => 'cancelled'};
@Slim::Utils::Timers::scheduled = ();
$manager->_tick;
is(scalar @Slim::Utils::Timers::scheduled, 0, 'no timer remains after cancellation');
my $failed_manager = Plugins::LibrarySignals::ExactCreditIndexManager->new;
$failed_manager->request(%request);
my $failed_worker = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[-1];
$failed_worker->{throw} = 1;
ok(eval { $failed_manager->_tick; 1 }, 'worker polling failure does not escape the server timer');
ok(!defined($failed_manager->{ready}), 'polling failure cannot publish an index');
ok($failed_worker->{cancelled}, 'polling failure attempts to cancel the worker');
my @failures;
my $diagnosed = Plugins::LibrarySignals::ExactCreditIndexManager->new(on_failure => sub { push @failures, $_[0] });
$diagnosed->request(%request);
$Plugins::LibrarySignals::ExactCreditIndexWorker::started[-1]{result} = {state=>'failed',error=>'worker exited unexpectedly'};
$diagnosed->_tick;
like($failures[0] || '', qr/worker exited unexpectedly/, 'failed background preparation reports actionable failure context');
my $live = Plugins::LibrarySignals::ExactCreditIndexManager->new;
my %live_request = (program => '/private/native', directory => '/private/cache',
    output => '/private/cache/final-index', source_guard => bless({}, 'PinnedLiveSources'),
    is_current => sub { 1 }, generation_token => 'generation-1',
    live_sources => { identities => '/live/identity', bliss => '/live/bliss', catalogue => '/live/catalogue' });
is($live->request_from_live(%live_request)->{state}, 'pending', 'live sources initiate snapshot preparation');
for my $key (qw(identities bliss catalogue)) {
    my $child = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[-1];
    ok($child->{snapshot}, "$key is captured by a snapshot worker");
    is($child->{args}{source}, $live_request{live_sources}{$key}, "$key snapshot uses the requested source");
    $child->{result} = { state => 'completed', artifact => { kind => $child->{args}{kind}, path => $child->{args}{output}, sha256 => 'f' x 64 } };
    $live->_tick;
}
my $index_child = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[-1];
ok(!$index_child->{snapshot}, 'the verified index is built only after all snapshots complete');
$index_child->{result} = {state => 'completed', artifact => {kind => 'exact-credit-index-v1', path => $live_request{output}, sha256 => 'e' x 64}};
$live->_tick;
my $live_ready = $live->request_from_live(%live_request);
is($live_ready->{state}, 'ready', 'a current completed index and its captured snapshots are reusable');
is($live_ready->{sources}{bliss}{sha256}, 'f' x 64, 'the ready result retains the snapshot hash');
my $live_current = 1;
my $stale = Plugins::LibrarySignals::ExactCreditIndexManager->new;
my %stale_request = (%live_request, output => '/private/cache/stale-index', is_current => sub { $live_current });
$stale->request_from_live(%stale_request);
my $stale_child = $Plugins::LibrarySignals::ExactCreditIndexWorker::started[-1];
$stale_child->{result} = { state => 'completed', artifact => { kind => $stale_child->{args}{kind}, path => $stale_child->{args}{output}, sha256 => 'f' x 64 } };
$live_current = 0;
$stale->_tick;
ok(!defined($stale->{ready}), 'a source change during capture cannot publish a snapshot as an index');
ok(!defined($stale->{active}), 'a source change stops further preparation');
my $observed = Plugins::LibrarySignals::ExactCreditIndexManager->new;
my %observed_request = (program => '/private/native', directory => '/private/cache', live_sources => $live_request{live_sources});
is($observed->request_live_observed(%observed_request)->{state}, 'pending', 'provider opens a source guard and starts a background build');
my $first_guard = $Plugins::LibrarySignals::ExactCreditSourceGuard::created[-1];
my $first_output = $observed->{active}{output};
is($observed->request_live_observed(%observed_request)->{state}, 'pending', 'matching requests reuse the active observer');
is($Plugins::LibrarySignals::ExactCreditSourceGuard::created[-1], $first_guard, 'the same observer is retained between requests');
$first_guard->{current} = 0;
my $first_child = $observed->{active}{worker};
$first_child->{result} = {state => 'failed'};
$observed->_tick;
is($observed->request_live_observed(%observed_request)->{state}, 'pending', 'changed sources start a new generation');
isnt($Plugins::LibrarySignals::ExactCreditSourceGuard::created[-1], $first_guard, 'changed sources obtain a new observer');
isnt($observed->{active}{output}, $first_output, 'each generation uses a distinct index path');
done_testing();
