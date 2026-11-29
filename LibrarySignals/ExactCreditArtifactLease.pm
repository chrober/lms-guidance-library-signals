package Plugins::LibrarySignals::ExactCreditArtifactLease;

use strict;
use warnings;

sub new { return bless { source_guard => $_[1], files => [] }, $_[0] }

sub add {
    my ($self, $path) = @_;
    my @stat = stat($path);
    return 0 unless @stat && $stat[1];
    push @{$self->{files}}, { path => $path, device => $stat[0], inode => $stat[1] };
    return 1;
}

sub DESTROY {
    my ($self) = @_;
    for my $file (@{$self->{files}}) {
        my @stat = stat($file->{path});
        unlink $file->{path} if @stat && $stat[0] == $file->{device} && $stat[1] == $file->{inode};
    }
}

1;
