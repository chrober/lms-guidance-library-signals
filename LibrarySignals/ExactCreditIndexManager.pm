package Plugins::LibrarySignals::ExactCreditIndexManager;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Spec;
use Time::HiRes qw(time);
use Slim::Utils::Timers;
use Plugins::LibrarySignals::ExactCreditIndexWorker;

# The caller supplies immutable source descriptors, a guard retaining their
# lifetime, and a cheap callback observing the live source generations. No
# fingerprinting or catalogue scan happens in the server event loop here.
sub new { my ($class, %args) = @_; return bless { on_failure => $args{on_failure} }, $class }
sub _failure { my ($self, $message) = @_; eval { $self->{on_failure}->($message) } if ref($self->{on_failure}) eq 'CODE' }

sub _current {
    my ($check) = @_;
    return 0 unless ref($check) eq 'CODE';
    return eval { $check->() ? 1 : 0 } || 0;
}

sub request_live_observed {
    my ($self, %args) = @_;
    return { state => 'unavailable' } if $self->{stopping} || ref($args{live_sources}) ne 'HASH'
        || !defined($args{directory}) || ref($args{directory}) || !length($args{directory});
    my @paths = map { $args{live_sources}{$_} } qw(identities bliss catalogue);
    return { state => 'unavailable' } if grep { !defined($_) || ref($_) || !length($_) } @paths;
    my $path_key = sha256_hex(join "\0", @paths);
    my $observed = $self->{observed};
    unless ($observed && $observed->{path_key} eq $path_key && eval { $observed->{guard}->is_current }) {
        my $guard = eval {
            require Plugins::LibrarySignals::ExactCreditSourceGuard;
            Plugins::LibrarySignals::ExactCreditSourceGuard->new(\@paths);
        };
        unless ($guard) {
            delete $self->{observed};
            return { state => 'unavailable' };
        }
        my $generation = join '-', $$, int(time() * 1_000_000), ++$self->{generation_sequence};
        $observed = $self->{observed} = { path_key => $path_key, guard => $guard, generation => $generation };
    }
    my $guard = $observed->{guard};
    return $self->request_from_live(%args,
        source_guard => $guard, is_current => sub { $guard->is_current }, generation_token => $observed->{generation},
        output => File::Spec->catfile($args{directory}, 'exact-credit-' . $observed->{generation} . '.sqlite'));
}

sub request_from_live {
    my ($self, %args) = @_;
    return { state => 'unavailable' } if $self->{stopping}
        || ref($args{live_sources}) ne 'HASH' || !ref($args{source_guard}) || !_current($args{is_current})
        || !defined($args{generation_token}) || ref($args{generation_token}) || !length($args{generation_token})
        || !defined($args{output}) || ref($args{output}) || !length($args{output});
    my @paths = map { $args{live_sources}{$_} } qw(identities bliss catalogue);
    return { state => 'unavailable' } if grep { !defined($_) || ref($_) || !length($_) } @paths;
    my $key = sha256_hex(join "\0", 'live-v1', $args{generation_token}, @paths);
    if ($self->{ready} && $self->{ready}{key} eq $key && _current($self->{ready}{is_current})) {
        return { state => 'ready', %{$self->{ready}} };
    }
    delete $self->{ready};
    return { state => 'pending' } if $self->{active};
    my $active = { key => $key, live_sources => { %{$args{live_sources}} }, sources => {},
        is_current => $args{is_current}, source_guard => $args{source_guard},
        program => $args{program}, directory => $args{directory}, output => $args{output}, stage => 0 };
    require Plugins::LibrarySignals::ExactCreditArtifactLease;
    $active->{artifact_lease} = Plugins::LibrarySignals::ExactCreditArtifactLease->new($args{source_guard});
    my $started = eval { $self->_start_live_stage($active); 1 };
    return { state => 'failed', error => $@ || 'Cannot start snapshot worker' } unless $started;
    $self->{active} = $active;
    $self->_schedule;
    return { state => 'pending' };
}

sub _start_live_stage {
    my ($self, $active) = @_;
    my @keys = qw(identities bliss catalogue);
    my @kinds = qw(lyrion-track-identities-v1 bliss-analysis-snapshot-v1 lms-catalogue-snapshot-v1);
    my $stage = $active->{stage};
    if ($stage < @keys) {
        my $key = $keys[$stage];
        $active->{worker} = Plugins::LibrarySignals::ExactCreditIndexWorker->start_snapshot(
            program => $active->{program}, directory => $active->{directory},
            source => $active->{live_sources}{$key}, output => $active->{output} . ".${key}.sqlite", kind => $kinds[$stage]);
    } else {
        $active->{worker} = Plugins::LibrarySignals::ExactCreditIndexWorker->start(
            program => $active->{program}, directory => $active->{directory}, output => $active->{output}, sources => $active->{sources});
    }
    die 'Cannot launch preparation worker' unless $active->{worker};
}

sub request {
    my ($self, %args) = @_;
    return { state => 'unavailable' } if $self->{stopping};
    my $sources = $args{sources};
    unless (ref($sources) eq 'HASH' && ref($args{source_guard}) && _current($args{is_current})) {
        delete $self->{ready};
        return { state => 'unavailable' };
    }
    my @hashes;
    my %frozen;
    for my $key (qw(identities bliss catalogue)) {
        my $item = $sources->{$key};
        return { state => 'unavailable' } unless ref($item) eq 'HASH'
            && defined($item->{path}) && !ref($item->{path}) && length($item->{path})
            && defined($item->{sha256}) && $item->{sha256} =~ /\A[0-9a-f]{64}\z/;
        $frozen{$key} = { path => $item->{path}, sha256 => $item->{sha256} };
        push @hashes, $item->{sha256};
    }
    my $key = sha256_hex(join "\0", @hashes);
    if ($self->{ready} && $self->{ready}{key} eq $key) {
        return { state => 'ready', %{$self->{ready}} }
            if _current($self->{ready}{is_current});
    }
    delete $self->{ready};
    return { state => 'pending' } if $self->{active};
    my $worker = eval { Plugins::LibrarySignals::ExactCreditIndexWorker->start(
        program => $args{program}, output => $args{output}, directory => $args{directory}, sources => \%frozen,
    ) };
    return { state => 'failed', error => $@ || 'Cannot start index worker' } unless $worker;
    $self->{active} = { worker => $worker, key => $key, sources => \%frozen,
        is_current => $args{is_current}, source_guard => $args{source_guard} };
    $self->_schedule;
    return { state => 'pending' };
}

sub _schedule {
    my ($self) = @_;
    Slim::Utils::Timers::setTimer($self, time() + 0.25, \&_timer);
}

sub _timer { $_[0]->_tick }

sub _tick {
    my ($self) = @_;
    my $active = $self->{active} or return;
    my $result = eval { $active->{worker}->poll };
    unless (ref($result) eq 'HASH') {
        $self->_failure('Cannot poll index preparation worker');
        eval { $active->{worker}->cancel };
        # Poll again to reap a cancelled child, but never retry a broken
        # poller indefinitely in the server event loop.
        if (++$active->{poll_errors} < 3) {
            $self->_schedule;
        } else {
            delete $self->{active};
        }
        return;
    }
    if (($result->{state} || '') =~ /\A(?:running|cancelling)\z/) {
        $self->_schedule;
        return;
    }
    $self->_failure($result->{error} || 'Index preparation worker failed') if ($result->{state} || '') eq 'failed';
    $self->_failure('Source database changed during index preparation')
        if !$self->{stopping} && ($result->{state} || '') eq 'completed' && !_current($active->{is_current});
    if ($active->{artifact_lease} && ($result->{state} || '') eq 'completed' && ref($result->{artifact}) eq 'HASH') {
        my @keys = qw(identities bliss catalogue);
        my $expected = $active->{stage} < 3 ? $active->{output} . '.' . $keys[$active->{stage}] . '.sqlite' : $active->{output};
        $active->{artifact_lease}->add($expected) if ($result->{artifact}{path} || '') eq $expected;
    }
    if (exists($active->{stage}) && !$self->{stopping} && ($result->{state} || '') eq 'completed'
        && $active->{stage} < 3 && ref($result->{artifact}) eq 'HASH' && _current($active->{is_current})) {
        my @keys = qw(identities bliss catalogue);
        my $artifact = $result->{artifact};
        my $key = $keys[$active->{stage}];
        if (defined($artifact->{path}) && $artifact->{path} eq $active->{output} . ".${key}.sqlite"
            && ($artifact->{sha256} || '') =~ /\A[0-9a-f]{64}\z/) {
            $active->{sources}{$key} = { path => $artifact->{path}, sha256 => $artifact->{sha256} };
            $active->{stage}++;
            if (eval { $self->_start_live_stage($active); 1 }) {
                $self->_schedule;
                return;
            }
            $self->_failure('Cannot start the next index preparation stage');
        }
        delete $self->{active};
        return;
    }
    if (!$self->{stopping} && ($result->{state} || '') eq 'completed'
        && (!exists($active->{stage}) || $active->{stage} == 3)
        && ref($result->{artifact}) eq 'HASH' && ($result->{artifact}{kind} || '') eq 'exact-credit-index-v1'
        && _current($active->{is_current})) {
        $self->{ready} = { key => $active->{key}, artifact => $result->{artifact},
            sources => $active->{sources}, is_current => $active->{is_current}, source_guard => $active->{artifact_lease} || $active->{source_guard} };
    }
    delete $self->{active};
    return;
}

sub shutdown {
    my ($self) = @_;
    $self->{stopping} = 1;
    delete $self->{ready};
    delete $self->{observed};
    Slim::Utils::Timers::killTimers($self, \&_timer);
    if ($self->{active}) {
        $self->{active}{worker}->cancel;
        $self->_schedule;
    }
    return;
}

1;
