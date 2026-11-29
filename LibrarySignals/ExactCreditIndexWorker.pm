package Plugins::LibrarySignals::ExactCreditIndexWorker;

use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use JSON::PP ();
use POSIX ();
use Scalar::Util qw(weaken);
use Errno qw(ECHILD EINTR);

# This worker only builds an index from caller-owned immutable snapshots. A
# consumer must separately verify source freshness before using its artifact.
sub start {
    my ($class, %args) = @_;
    my $sources = $args{sources};
    die 'Trusted source descriptors are required' unless ref($sources) eq 'HASH';
    for my $key (qw(identities bliss catalogue)) {
        my $source = $sources->{$key};
        die "Invalid $key source" unless ref($source) eq 'HASH'
            && defined($source->{path}) && !ref($source->{path}) && length($source->{path})
            && defined($source->{sha256}) && $source->{sha256} =~ /\A[0-9a-f]{64}\z/;
    }
    return $class->_start_process(\%args, 'exact-credit-index-v1', 'build-exact-credit-index',
        $sources->{identities}{path}, $sources->{identities}{sha256},
        $sources->{bliss}{path}, $sources->{bliss}{sha256},
        $sources->{catalogue}{path}, $sources->{catalogue}{sha256});
}

sub start_snapshot {
    my ($class, %args) = @_;
    die 'Invalid snapshot source' unless defined($args{source}) && !ref($args{source}) && length($args{source});
    die 'Invalid snapshot kind' unless ($args{kind} || '') =~ /\A(?:lyrion-track-identities|bliss-analysis-snapshot|lms-catalogue-snapshot)-v1\z/;
    my %kind = ('lyrion-track-identities-v1' => 'identities', 'bliss-analysis-snapshot-v1' => 'bliss', 'lms-catalogue-snapshot-v1' => 'catalogue');
    return $class->_start_process(\%args, $args{kind}, 'snapshot-exact-credit-source', $kind{$args{kind}}, $args{source});
}

sub _start_process {
    my ($class, $arg_ref, $kind, @command_args) = @_;
    my %args = %$arg_ref;
    my ($program, $output, $directory) = @args{qw(program output directory)};
    die 'Invalid worker paths' unless defined($program) && !ref($program) && length($program)
        && defined($output) && !ref($output) && length($output)
        && defined($directory) && !ref($directory) && -d $directory;
    my $root = abs_path($directory);
    my $parent = abs_path(dirname($output));
    die 'Index output must be inside its worker directory' unless defined($root) && defined($parent) && $root eq $parent;
    die 'Index output already exists' if -e $output;
    require Proc::Background;
    my ($out, $stdout_path) = tempfile('credit-index-stdout-XXXXXX', DIR => $directory, UNLINK => 0);
    my ($err, $stderr_path) = tempfile('credit-index-stderr-XXXXXX', DIR => $directory, UNLINK => 0);
    my @command = ($program, @command_args, $output);
    my $options = { autodie => 1, die_upon_destroy => 0, stdin => undef, stdout => $out, stderr => $err };
    my $process = eval {
        if (tied *STDERR && $^O ne 'MSWin32') {
            my $saved = POSIX::dup(2);
            die "Cannot preserve server error output: $!" if !defined($saved) || $saved < 0;
            my ($result, $failure);
            {
                local *STDERR;
                eval { open STDERR, '>&=2' or die "Cannot prepare worker error output: $!";
                    $result = Proc::Background->new($options, @command); 1 } or $failure = $@;
                close STDERR;
                POSIX::dup2($saved, 2) >= 0 or die "Cannot restore server error output: $!";
            }
            POSIX::close($saved);
            die $failure if defined $failure;
            $result;
        } else {
            Proc::Background->new($options, @command);
        }
    };
    my $error = $@;
    close $out; close $err;
    unless ($process) {
        unlink $stdout_path; unlink $stderr_path;
        die "Cannot start exact-credit index worker: $error";
    }
    my $self = bless { process => $process, stdout_path => $stdout_path, stderr_path => $stderr_path, output => $output, kind => $kind }, $class;
    if ($^O ne 'MSWin32' && $INC{'EV.pm'}) {
        my $weak = $self;
        weaken($weak);
        $self->{child_watcher} = EV::child($process->pid, 0, sub {
            my ($watcher) = @_;
            $weak->{child_status} = $watcher->rstatus if $weak;
            $watcher->stop;
        });
    }
    return $self;
}

sub _process_state {
    my ($self) = @_;
    if ($self->{child_watcher}) {
        return { state => 'running' } unless defined $self->{child_status};
        return { state => $self->{child_status} == 0 ? 'completed' : 'failed' };
    }
    return _poll_process($self->{process});
}

sub _poll_process {
    my ($process) = @_;
    if ($^O eq 'MSWin32') {
        return { state => 'running' } if $process->alive;
        my ($code, $signal) = ($process->exit_code, $process->exit_signal);
        return { state => defined($code) && defined($signal) && !$code && !$signal ? 'completed' : 'failed' };
    }
    my $pid = $process->pid;
    my $waited = waitpid($pid, POSIX::WNOHANG());
    return { state => 'running' } if $waited == 0 || ($waited < 0 && $! == EINTR);
    return { state => 'failed', error => 'Worker exit status is unavailable' } if $waited < 0 && $! == ECHILD;
    return { state => 'failed', error => "Cannot wait for worker: $!" } if $waited < 0;
    my $status = $?;
    return { state => $status == 0 ? 'completed' : 'failed' };
}

sub poll {
    my ($self) = @_;
    return $self->{terminal} if $self->{terminal};
    my $state = $self->_process_state;
    return { state => $self->{cancel_requested} ? 'cancelling' : 'running' } if $state->{state} eq 'running';
    my $error = $state->{error} || 'Index worker failed';
    if ($state->{state} eq 'failed' && !$state->{error}) {
        my $details = eval {
            open my $fh, '<:raw', $self->{stderr_path} or die $!;
            read($fh, my $buffer, 4096); close $fh;
            $buffer;
        };
        if (defined $details && length $details) {
            $details =~ s/[\x00-\x1f\x7f]+/ /g;
            $error .= ': ' . $details;
        }
    }
    my $result = { state => 'failed', error => $error };
    if ($self->{cancel_requested}) {
        $result = { state => 'cancelled' };
    } elsif ($state->{state} eq 'completed' && -f $self->{output} && -s $self->{stdout_path} && -s $self->{stdout_path} <= 8192) {
        my $report = eval {
            open my $fh, '<:raw', $self->{stdout_path} or die $!;
            local $/; my $data = <$fh>; close $fh;
            JSON::PP->new->decode($data);
        };
        if (ref($report) eq 'HASH' && ($report->{schema_version} || 0) == 1
            && ($report->{sha256} || '') =~ /\A[0-9a-f]{64}\z/) {
            $result = { state => 'completed', artifact => {
                kind => $self->{kind}, path => $self->{output}, sha256 => $report->{sha256},
            } };
        }
    }
    unlink $self->{stdout_path};
    unlink $self->{stderr_path};
    return $self->{terminal} = $result;
}

sub _signal_process {
    my ($process) = @_;
    # Proc::Background's Win32 terminate can wait for many seconds. Mark the
    # result cancelled there and let the child finish without blocking LMS.
    return 1 if $^O eq 'MSWin32';
    return kill 'TERM', $process->pid;
}

sub cancel {
    my ($self) = @_;
    return if $self->{terminal} || $self->{cancel_requested};
    my $state = $self->_process_state;
    if ($state->{state} ne 'running') {
        # The process was already reaped; discard its result rather than
        # polling its PID a second time after cancellation.
        $self->{cancel_requested} = 1;
        unlink $self->{stdout_path}; unlink $self->{stderr_path};
        $self->{terminal} = { state => 'cancelled' };
        return 1;
    }
    $self->{cancel_requested} = 1;
    _signal_process($self->{process});
    return 1;
}

1;
