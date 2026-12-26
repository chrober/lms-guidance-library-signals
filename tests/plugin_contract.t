use strict;
use warnings;
use Test::More;
use File::Spec;
use lib '.';

{
    package TestPrefs;
    sub new { bless { values => {} }, shift }
    sub init { }
    sub get { $_[0]->{values}->{$_[1]} }
    sub set { $_[0]->{values}->{$_[1]} = $_[2] }

    package Slim::Utils::Prefs;
    my %prefs;
    sub preferences { $prefs{$_[0]} ||= TestPrefs->new }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;

    package Slim::Plugin::Base;
    sub import { }
    sub initPlugin { 1 }
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;

    package main;
    sub WEBUI { 0 }
}

require 'LibrarySignals/Provider.pm';
$INC{'Plugins/LibrarySignals/Provider.pm'} = $INC{'LibrarySignals/Provider.pm'};
require 'LibrarySignals/Plugin.pm';

is(Plugins::LibrarySignals::Plugin->getDisplayName,
    'PLUGIN_LIBRARYSIGNALS_NAME',
    'plugin publishes the localized provider name');
my $strings_path = File::Spec->catfile('LibrarySignals', 'strings.txt');
open my $strings, '<', $strings_path or die "Cannot read $strings_path: $!";
my $strings_text = do { local $/; <$strings> };
close $strings;
like($strings_text, qr/PLUGIN_LIBRARYSIGNALS_NAME\s+EN\s+Bliss Guidance: Library Signals/,
    'localized display name uses the Bliss Guidance family name');
my $descriptor = Plugins::LibrarySignals::Plugin->guidance_provider_descriptor_v1;
{
    no warnings 'redefine';
    my ($received, $result);
    local *Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1 = sub {
        $received = [@_[0,1]];
        $_[2]->({available=>1, artifacts=>[]});
    };
    my $hook = Plugins::LibrarySignals::Plugin->can('guidance_provider_acquire_artifacts_v1');
    ok($hook, 'plugin publishes the generic artifact acquisition hook');
    if ($hook) {
        Plugins::LibrarySignals::Plugin->guidance_provider_acquire_artifacts_v1({policy=>1}, {job_id=>'j'}, sub { $result=shift });
        is_deeply($received, [{policy=>1}, {job_id=>'j'}], 'plugin forwards the resolved policy and frozen job context');
        ok($result->{available}, 'plugin forwards the asynchronous acquisition result');
    } else {
        fail('plugin forwards the resolved policy and frozen job context');
        fail('plugin forwards the asynchronous acquisition result');
    }
}
is($descriptor->{provider_id}, 'library-signals',
    'plugin forwards the public provider descriptor');

{
    no warnings 'redefine';
    my @received;
    local *Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1 = sub {
        @received = @_;
        return { id => 'library-signals-guidance' };
    };

    my $policy = { playcount_influence => -80 };
    my $context = { candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1' } };
    my $config = Plugins::LibrarySignals::Plugin->guidance_provider_native_spi_config_v1(
        $policy, $context,
    );

    is_deeply($config, { id => 'library-signals-guidance' },
        'plugin returns the native provider configuration');
    is_deeply(\@received, [$policy, $context],
        'plugin removes its class invocant before forwarding native factory arguments');
}

{
    no warnings 'redefine';
    my @received;
    local *Plugins::LibrarySignals::Provider::guidance_provider_log_events_v1 = sub {
        @received = @_;
        return 1;
    };
    my $events = [{ event => 'library_signals_prepared' }];
    my $context = { host => 'fixture' };
    ok(Plugins::LibrarySignals::Plugin->guidance_provider_log_events_v1($events, $context),
        'plugin forwards native provider log events');
    is_deeply(\@received, [$events, $context],
        'plugin removes its class invocant before forwarding provider log events');
}

{
    no warnings 'redefine';
    my $called = 0;
    local *Plugins::LibrarySignals::Provider::shutdown_exact_credit_index = sub { $called++ };
    Plugins::LibrarySignals::Plugin->shutdownPlugin;
    is($called, 1, 'plugin shutdown stops the provider index manager');
}
done_testing;
