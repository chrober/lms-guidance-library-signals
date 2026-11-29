package Plugins::LibrarySignals::ExactCreditSourceGuard;

use strict;
use warnings;
use DBI;

# Keep independent read-only connections open: data_version is meaningful only
# when successive readings are made on the same SQLite connection.
sub new {
    my ($class, $paths) = @_;
    die 'Source paths are required' unless ref($paths) eq 'ARRAY' && @$paths;
    my $self = bless { sources => [], stale => 0 }, $class;
    for my $path (@$paths) {
        die 'Invalid source path' unless defined($path) && !ref($path) && length($path);
        my @before = stat($path);
        die 'Source file identity is unavailable' unless @before && $before[1];
        my $dbh = DBI->connect('dbi:SQLite:dbname=' . $path, '', '', {
            RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_open_flags => 1,
        }) or die 'Cannot open source observer';
        my ($version) = $dbh->selectrow_array('PRAGMA data_version');
        my @after = stat($path);
        die 'Source changed while opening observer' unless defined($version) && @after
            && $before[0] == $after[0] && $before[1] == $after[1];
        push @{$self->{sources}}, { path => $path, dbh => $dbh, device => $after[0], inode => $after[1], version => $version };
    }
    return $self;
}

sub is_current {
    my ($self) = @_;
    return 0 if $self->{stale};
    for my $source (@{$self->{sources}}) {
        my @stat = stat($source->{path});
        my $current = eval { ($source->{dbh}->selectrow_array('PRAGMA data_version'))[0] };
        unless (@stat && $stat[0] == $source->{device} && $stat[1] == $source->{inode}
            && defined($current) && $current == $source->{version}) {
            $self->{stale} = 1;
            return 0;
        }
    }
    return 1;
}

sub DESTROY {
    my ($self) = @_;
    eval { $_->{dbh}->disconnect for @{$self->{sources} || []} };
}

1;
