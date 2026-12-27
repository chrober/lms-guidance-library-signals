use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use lib '.';

{
    package TestPrefs;
    sub new { bless { values => {} }, shift }
    sub init {
        # Mimic a newly installed provider before its settings page has ever
        # persisted a preference file. Defaults must still be published.
        return;
    }
    sub get { $_[0]->{values}{$_[1]} }
    sub set { $_[0]->{values}{$_[1]} = $_[2] }

    package Slim::Utils::Prefs;
    our $PREFS = TestPrefs->new;
    sub import { }
    sub preferences { return $PREFS }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;

    package Slim::Utils::SQLiteHelper;
    sub dbFile { return '' }
    $INC{'Slim/Utils/SQLiteHelper.pm'} = __FILE__;

    package Slim::Utils::PluginManager;
    our @ENABLED;
    sub enabledPlugins { return @ENABLED }
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;

    package TestLog;
    sub new { bless { lines => [] }, shift }
    sub is_debug { 1 }
    sub is_info { 1 }
    sub debug { push @{$_[0]{lines}}, ['debug', $_[1]] }
    sub info { push @{$_[0]{lines}}, ['info', $_[1]] }
    sub warn { push @{$_[0]{lines}}, ['warning', $_[1]] }
    sub error { push @{$_[0]{lines}}, ['error', $_[1]] }

    package Slim::Utils::Log;
    our $LOGGER = TestLog->new;
    sub addLogCategory { return $LOGGER }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
}

require 'LibrarySignals/Provider.pm';

{
    my $descriptor = {kind=>'eligible-candidate-identities-v1', path=>'/trusted/inventory.json',sha256=>'a' x 64};
    my $result;
    Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1(
        {}, {candidate_identity_artifact=>$descriptor}, sub { $result=shift });
    ok($result->{available},'a trusted host inventory needs no in-memory candidate list');
    is_deeply($result->{artifacts},[],'host-owned file is not duplicated as a provider artifact');
    ok(!$result->{artifact_lease_v1},'provider never assumes ownership of the host inventory');
    for my $bad ({sha256=>'bad'},{path=>''},{kind=>'wrong'}) {
        Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1(
            {}, {candidate_identity_artifact=>{%$descriptor,%$bad}}, sub { $result=shift });
        ok(!$result->{available},'invalid host inventory fails closed');
    }
}

{
    no warnings 'redefine';
    my $directory = tempdir(CLEANUP=>1);
    local *Plugins::LibrarySignals::Provider::_job_artifact_root = sub { $directory };
    my $result;
    Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1({}, {
        candidates=>[{candidate_id=>'file:///music/a', lms_urlmd5=>'a' x 32},
            {candidate_id=>'file:///music/b', lms_urlmd5=>'b' x 32}],
    }, sub { $result=shift });
    ok($result->{available}, 'frozen generic candidates produce a provider-owned identity artifact');
    if ($result->{available}) {
        my $artifact = $result->{artifacts}[0];
        open my $fh, '<:raw', $artifact->{path} or die $!;
        my $content = decode_json(do { local $/; <$fh> });
        close $fh;
        is_deeply([map { $_->{candidate_id} } @{$content->{candidates}}],
            ['file:///music/a','file:///music/b'], 'artifact contains exactly the frozen candidates');
        my $registered;
        local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
            {available=>1, program=>'provider-binary', persist_db=>'persist.db', alternative_play_count_available=>0};
        };
        my $config = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1({}, {
            as_of_unix_seconds=>123, provider_artifacts=>$result->{artifacts},
            provider_artifact_lease_v1=>$result->{artifact_lease_v1},
            register_resource_lease_v1=>sub { $registered=shift; 1 },
        });
        is($config->{artifacts}[0]{path}, $artifact->{path}, 'native factory consumes the generic artifact');
        ok($registered && $registered->{durable} && -f $artifact->{path}, 'artifact stays leased until the reader is reaped');
        $registered->{release}->();
        ok(!-e $artifact->{path}, 'lease release removes the provider-owned artifact');
    } else {
        fail($_) for ('artifact contains exactly the frozen candidates', 'native factory consumes the generic artifact',
            'artifact stays leased until the reader is reaped', 'lease release removes the provider-owned artifact');
    }
    my $bad;
    Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1({}, {
        candidates=>[{candidate_id=>'same', lms_urlmd5=>'a' x 32}, {candidate_id=>'same', lms_urlmd5=>'b' x 32}],
    }, sub { $bad=shift });
    ok(!$bad->{available}, 'ambiguous duplicate candidate IDs fail closed');
}

{
    no warnings 'redefine';
    local *Slim::Utils::SQLiteHelper::dbFile = sub { return @_ == 1 ? '/configured/custom-library.db' : '/incorrect/library.db' };
    is(Plugins::LibrarySignals::Provider::_catalogue_db(), '/configured/custom-library.db',
        'uses the actual configured catalogue path rather than assuming its filename');
}

my $without_apc = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
my ($identity_without_lab) = grep { $_->{key} eq 'artist_identity_mode' } @{$without_apc->{controls}};
ok($identity_without_lab, 'provider exposes artist identity policy');
ok(!grep($_ eq 'follow_lab', @{$identity_without_lab->{values}}), 'follow Lab is unavailable when Lab is disabled');
my %identity_values = map { $_ => 1 } @{$identity_without_lab->{values}};
ok(!grep(!$identity_values{$_}, keys %{$identity_without_lab->{option_labels}}), 'identity labels only reference available choices');
ok(!scalar(grep { $_->{key} eq 'use_alternative_play_count' } @{$without_apc->{controls}}),
    'hosts receive no APC control when Alternative Play Count is unavailable');
@Slim::Utils::PluginManager::ENABLED = ('Plugins::AlternativePlayCount::Plugin');
my $descriptor = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
is($descriptor->{protocol_version}, 1, 'publishes descriptor protocol v1');
is($descriptor->{provider_id}, 'library-signals', 'publishes stable provider ID');
is($descriptor->{settings_schema_version}, 3,
    'descriptor schema revision covers aggregate listening controls');
is($descriptor->{display_name}, 'Bliss Guidance: Library Signals',
    'publishes the Bliss Guidance family name for host discovery');
is($descriptor->{native_spi}{provider_id}, 'library-signals-guidance',
    'maps to native provider ID');
is($descriptor->{native_spi}{spi_version}, 3, 'advertises the native v3 protocol');
is($descriptor->{native_spi}{protocol}, 'bliss-guidance-jsonl-v3', 'advertises the host-neutral v3 wire protocol');
is($descriptor->{native_spi}{realtime_score_deadline_ms}, 500,
    'provider declares its established real-time score budget');
is($descriptor->{presentation}{listening_history_logging}{channels}{playcount}, 'playcount',
    'provider declares its play-count observation role to generic hosts');
is($descriptor->{presentation}{listening_history_logging}{controls}{last_played_horizon_days}, 'last_played_horizon_days',
    'provider declares its last-played horizon control role');
is_deeply(
    $descriptor->{native_spi}{channels},
    {
        play_count => 'playcount',
        last_played => 'last_played',
        library_age => 'library_age',
        album_play_count => 'album_playcount',
        artist_play_count => 'artist_playcount',
        album_last_played => 'album_last_played',
        artist_last_played => 'artist_last_played',
    },
    'publishes stable capability-to-channel mapping',
);
my %signal_controls = map { $_->{key} => $_ } @{$descriptor->{controls}};
for my $key (qw(playcount_influence album_playcount_influence artist_playcount_influence
        last_played_influence album_last_played_influence artist_last_played_influence)) {
    is($signal_controls{$key}{guidance_combination}, 'bounded_family', "$key declares bounded family scoring");
}
is($signal_controls{library_age_influence}{guidance_combination}, 'independent',
    'library age combines independently with listening history');
my ($apc_control) = grep {
    $_->{key} eq 'use_alternative_play_count'
} @{$descriptor->{controls}};
ok($apc_control, 'publishes the Alternative Play Count source as a host control');
is($apc_control->{type}, 'boolean', 'APC source is a checkbox control');
is($apc_control->{factory_default}, 0, 'APC source defaults to native Lyrion data');
ok($apc_control->{host_overridable}, 'hosts may override the provider APC default');

my $defaults = Plugins::LibrarySignals::Provider::guidance_provider_defaults_v1();
is($defaults->{artist_identity_mode}, 'shared_artist', 'shared artist is default without Lab');
{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::_lab_artist_mode = sub { 'primary_artist' };
    @Slim::Utils::PluginManager::ENABLED = ('Plugins::BlissMixerLab::Plugin');
    my $with_lab = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
    my ($identity) = grep { $_->{key} eq 'artist_identity_mode' } @{$with_lab->{controls}};
    ok(grep($_ eq 'follow_lab', @{$identity->{values}}), 'follow Lab is offered when Lab is enabled');
    is(Plugins::LibrarySignals::Provider::_resolve_artist_identity('follow_lab'), 'primary_artist', 'follow Lab uses its current artist identity');
    is(Plugins::LibrarySignals::Provider::_resolve_artist_identity('shared_artist'), 'shared_artist', 'explicit provider choice overrides Lab');
}
{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::_lab_artist_mode = sub { 'invalid_mode' };
    @Slim::Utils::PluginManager::ENABLED = ('Plugins::BlissMixerLab::Plugin');
    is(Plugins::LibrarySignals::Provider::_resolve_artist_identity('follow_lab'), 'shared_artist',
        'an invalid Lab setting uses the common shared-artist default');
}
@Slim::Utils::PluginManager::ENABLED = ('Plugins::AlternativePlayCount::Plugin');
for my $key (qw(album_playcount_influence artist_playcount_influence album_last_played_influence artist_last_played_influence)) {
    my ($control) = grep { $_->{key} eq $key } @{$descriptor->{controls}};
    ok($control && $control->{host_overridable} && $control->{render_as} eq 'slider', "$key is a host-overridable slider");
    is($defaults->{$key}, 0, "$key is neutral before the provider settings are saved");
}
is($defaults->{playcount_influence}, 0, 'play-count factory default is available before provider settings are saved');
is($defaults->{last_played_influence}, 0, 'last-played factory default is neutral');
is($defaults->{library_age_influence}, 0, 'library-age factory default is neutral');
is($defaults->{last_played_horizon_days}, 180, 'last-played default horizon is 180 days');
is($defaults->{library_age_horizon_days}, 365, 'library-age default horizon is 365 days');
is($defaults->{use_alternative_play_count}, 0,
    'native Lyrion listening history is the provider default');

@Slim::Utils::PluginManager::ENABLED = ();
ok(!Plugins::LibrarySignals::Provider::_alternative_play_count_available(),
    'missing Alternative Play Count is detected');
@Slim::Utils::PluginManager::ENABLED = ('Plugins::AlternativePlayCount::Plugin');
ok(Plugins::LibrarySignals::Provider::_alternative_play_count_available(),
    'enabled Alternative Play Count is detected');

my $status = Plugins::LibrarySignals::Provider::guidance_provider_status_v1();
ok(!$status->{available}, 'unavailable binary/database reports inactive provider');
is($status->{effective_default_fallbacks}->{artist_identity_mode}, 'follow_lab',
    'hosts can explain that the inherited identity temporarily falls back when Lab is unavailable');
ok($status->{alternative_play_count_available},
    'provider status reports Alternative Play Count independently of native availability');

my $config;
{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return {
            available => 1,
            reason => '',
            program => 'provider-binary',
            persist_db => 'persist.db',
            alternative_play_count_available => 1,
        };
    };
    $Slim::Utils::Prefs::PREFS->{values}->{use_alternative_play_count} = 0;
    $config = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { use_alternative_play_count => 1, playcount_influence => -80, last_played_influence => -40 },
        {
            as_of_unix_seconds => 123,
            candidate_identity_artifact => {
                kind => 'eligible-candidate-identities-v1',
                path => 'identities.json',
                sha256 => ('a' x 64),
            },
        },
    );
}
is($config->{options}->{listening_history_source}, 'alternative_play_count',
    'native configuration selects APC when a host override enables it and the backend is available');
is($config->{options}->{diagnostic_level}, 'debug',
    'native configuration follows the provider log category level');
ok(!exists $config->{options}->{aggregate_identity_mode}, 'track-only configuration does not activate catalogue aggregation');
is($config->{spi_version}, 3, 'native configuration identifies v3');
ok(!exists $config->{selected_channels}, 'provider does not decide the host channel weights');

{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return { available => 1, program => 'provider-binary', persist_db => 'persist.db', alternative_play_count_available => 0 };
    };
    local *Plugins::LibrarySignals::Provider::_catalogue_db = sub { return __FILE__ };
    my $aggregate = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { album_playcount_influence => -50 },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    is($aggregate->{options}->{aggregate_identity_mode}, 'shared_artist', 'aggregate request uses shared-artist fallback');
    is_deeply([map { $_->{kind} } @{$aggregate->{resources}}], ['lms-persist-sqlite-v1', 'lms-catalogue-sqlite-v1'], 'aggregate configuration adds the trusted catalogue resource');
    is($aggregate->{resources}->[1]->{access}, 'read_only', 'catalogue resource is read-only');
    my $legacy_host = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { album_playcount_influence => -50 },
        { as_of_unix_seconds => 123, candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    ok(!exists $legacy_host->{options}->{aggregate_identity_mode}, 'a host without bounded-family support receives no aggregate guidance');
}
{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return { available => 1, program => 'provider-binary', persist_db => 'persist.db', alternative_play_count_available => 0 };
    };
    local *Plugins::LibrarySignals::Provider::_catalogue_db = sub { return '' };
    my $without_catalogue = eval { Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { playcount_influence => -50, album_playcount_influence => -50 },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    ) };
    ok($without_catalogue, 'unavailable catalogue does not disable existing track guidance');
    ok(!exists $without_catalogue->{options}->{aggregate_identity_mode}, 'unavailable catalogue leaves aggregate guidance neutral');
}
{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub { return { available => 1, program => 'provider-binary', persist_db => 'persist.db' } };
    local *Plugins::LibrarySignals::Provider::_catalogue_db = sub { return __FILE__ };
    local *Plugins::LibrarySignals::Provider::_lab_artist_mode = sub { return 'exact_bliss_credit' };
    @Slim::Utils::PluginManager::ENABLED = ('Plugins::BlissMixerLab::Plugin');
    my $album_only = eval { Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { album_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    ) };
    ok($album_only, 'an unsupported artist identity does not block album-only guidance');
    is($album_only->{options}{aggregate_identity_mode}, 'shared_artist', 'album aggregation is enabled independently of Lab artist identity');
    my $artist_fallback = eval { Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    ) };
    ok($artist_fallback, 'unsupported exact credit does not disable existing track guidance');
    ok(!exists $artist_fallback->{options}->{aggregate_identity_mode}, 'unsupported artist aggregation remains neutral rather than using a different identity silently');
    local *Plugins::LibrarySignals::Provider::_bliss_analysis_db = sub { return __FILE__ };
    my $exact = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1,
          track_identity_snapshot => __FILE__, track_identity_snapshot_sha256 => ('c' x 64),
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    is($exact->{options}->{aggregate_identity_mode}, 'exact_bliss_credit',
        'following Lab uses exact Bliss-credit aggregation when trusted inputs are present');
    is_deeply([map { $_->{kind} } @{$exact->{resources}}],
        ['lms-persist-sqlite-v1', 'lms-catalogue-sqlite-v1',
         'lyrion-track-identities-sqlite-v1', 'bliss-analysis-sqlite-v1'],
        'exact-credit inputs are supplied as trusted read-only resources');
    {
        my $index_request;
        local *Plugins::LibrarySignals::Provider::_index_cache_directory = sub { '/trusted/cache' };
        local *Plugins::LibrarySignals::Provider::_request_exact_credit_index = sub { $index_request = $_[1]; return { state => 'pending' } };
        my $warming = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
            { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
            { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1,
              track_identity_snapshot => __FILE__, realtime_budget_ms => 500,
              candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
        );
        is_deeply($index_request->{live_sources}, { identities => __FILE__, bliss => __FILE__, catalogue => __FILE__ },
            'a real-time exact-credit request starts provider-owned background preparation from trusted sources');
        ok(!exists $warming->{options}{aggregate_identity_mode}, 'artist guidance remains neutral while the index warms');
    }
    my $realtime = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1,
          track_identity_snapshot => __FILE__, track_identity_snapshot_sha256 => ('c' x 64), realtime_budget_ms => 500,
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    ok(!exists $realtime->{options}->{aggregate_identity_mode},
        'slow exact-credit scan is not started inside a short real-time budget');
    ok(scalar(grep { $_->[0] eq 'warning' && $_->[1] =~ /real-time budget/ }
        @{$Slim::Utils::Log::LOGGER->{lines}}),
        'real-time identity fallback explains its budget limitation in the log');
    my $realtime_album = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, album_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1,
          track_identity_snapshot => __FILE__, track_identity_snapshot_sha256 => ('c' x 64), realtime_budget_ms => 500,
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    is($realtime_album->{options}->{aggregate_identity_mode}, 'shared_artist',
        'album guidance stays available when exact-credit artist guidance exceeds the budget');
    is($realtime_album->{options}->{omit_artist_aggregates}, 1,
        'real-time fallback does not substitute a different artist identity');

    my $bundle = { state => 'ready', artifact => {kind => 'exact-credit-index-v1', path => __FILE__, sha256 => 'd' x 64},
        sources => { identities => {path => __FILE__, sha256 => 'c' x 64}, bliss => {path => __FILE__, sha256 => 'e' x 64},
            catalogue => {path => __FILE__, sha256 => 'f' x 64} }, is_current => sub { 1 }, source_guard => bless({}, 'PinnedIndexSources') };
    local *Plugins::LibrarySignals::Provider::_request_exact_credit_index = sub { return $bundle };
    my $lease;
    my $indexed = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, exact_credit_index_request => {},
          register_freshness_lease_v1 => sub { $lease = shift; return 1 },
          track_identity_snapshot => __FILE__, track_identity_snapshot_sha256 => ('c' x 64),
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    is_deeply([map { $_->{kind} } @{$indexed->{artifacts}}],
        ['eligible-candidate-identities-v1', 'lyrion-track-identities-v1', 'bliss-analysis-snapshot-v1', 'lms-catalogue-snapshot-v1', 'exact-credit-index-v1'],
        'non-realtime exact-credit jobs pass the verified index and its bound snapshots');
    is($indexed->{resources}[1]{path}, __FILE__, 'indexed jobs use the bound catalogue snapshot');
    is($lease->{guard}, $bundle->{source_guard}, 'the host retains the source guard for the entire scoring session');
    ok(ref($lease) eq 'HASH' && ref($lease->{is_current}) eq 'CODE' && $lease->{is_current}->(),
        'the host receives the post-score freshness check');
    ok($lease->{retry_without_optional_resource_v1}, 'the provider permits a generic retry without its optional index');
    my $no_lease = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, exact_credit_index_request => {},
          track_identity_snapshot => __FILE__, track_identity_snapshot_sha256 => ('c' x 64),
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    ok(!grep($_->{kind} eq 'exact-credit-index-v1', @{$no_lease->{artifacts}}),
        'an indexed session is not exposed to a host unable to retain and recheck its lease');
    my $realtime_lease;
    my $fast = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, exact_credit_index_request => {}, realtime_budget_ms => 500,
          register_freshness_lease_v1 => sub { $realtime_lease = shift; return 1 },
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    is($fast->{options}{aggregate_identity_mode}, 'exact_bliss_credit', 'a verified ready index supports bounded real-time scoring');
    ok(scalar(grep { $_->{kind} eq 'exact-credit-index-v1' } @{$fast->{artifacts}}), 'real-time scoring supplies the ready index');
    ok($realtime_lease && $realtime_lease->{is_current}->(), 'real-time scoring retains a freshness lease');
    is_deeply([map { $_->{kind} } @{$fast->{artifacts}}],
        ['eligible-candidate-identities-v1','lms-catalogue-snapshot-v1','exact-credit-index-v1'],
        'real-time index scoring hashes only the files used during scoring');
    is_deeply($fast->{options}{exact_credit_index_source_hashes_v1}, { identities => 'c' x 64, bliss => 'e' x 64 },
        'real-time scoring retains both source bindings inside the verified index');
    my $fallback = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, exact_credit_index_request => {}, realtime_budget_ms => 500,
          disable_exact_credit_index_v1 => 1,
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    ok(!grep($_->{kind} eq 'exact-credit-index-v1', @{$fallback->{artifacts}}), 'timeout retry does not use the index');
    my $generic_fallback = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { artist_playcount_influence => -50, artist_identity_mode => 'follow_lab' },
        { as_of_unix_seconds => 123, bounded_signal_families_v1 => 1, exact_credit_index_request => {},
          realtime_budget_ms => 500, omit_optional_resource_v1 => 1,
          candidate_identity_artifact => { kind => 'eligible-candidate-identities-v1', path => 'identities.json', sha256 => ('a' x 64) } },
    );
    ok(!grep($_->{kind} eq 'exact-credit-index-v1', @{$generic_fallback->{artifacts}}),
        'generic optional-resource retry also omits the index');
}

{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return {
            available => 1,
            reason => '',
            program => 'provider-binary',
            persist_db => 'persist.db',
            alternative_play_count_available => 1,
        };
    };
    $Slim::Utils::Prefs::PREFS->{values}->{use_alternative_play_count} = 1;
    $config = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { use_alternative_play_count => 0 },
        {
            as_of_unix_seconds => 123,
            candidate_identity_artifact => {
                kind => 'eligible-candidate-identities-v1',
                path => 'identities.json',
                sha256 => ('a' x 64),
            },
        },
    );
}
is($config->{options}->{listening_history_source}, 'lyrion',
    'an explicit host override can select native Lyrion history over the provider APC default');

{
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return {
            available => 1,
            reason => '',
            program => 'provider-binary',
            persist_db => 'persist.db',
            alternative_play_count_available => 0,
        };
    };
    $config = Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(
        { use_alternative_play_count => 1 },
        {
            as_of_unix_seconds => 123,
            candidate_identity_artifact => {
                kind => 'eligible-candidate-identities-v1',
                path => 'identities.json',
                sha256 => ('a' x 64),
            },
        },
    );
}
is($config->{options}->{listening_history_source}, 'lyrion',
    'native configuration falls back to Lyrion when a saved APC choice is unavailable');

Plugins::LibrarySignals::Provider::guidance_provider_log_events_v1([
    {
        event_version => 'guidance_log_event_v1', level => 'info', phase => 'prepare',
        event => 'library_signals_sources', provider_id => 'library-signals-guidance',
        details => { source_by_channel => {
            playcount => 'alternative_play_count',
            last_played => 'alternative_play_count',
            library_age => 'lyrion',
        } },
    },
    {
        event_version => 'guidance_log_event_v1', level => 'info', phase => 'prepare',
        event => 'library_signals_prepared', provider_id => 'library-signals-guidance',
        result_count => 20,
        details => { known_playcounts => 18, known_last_played => 17, known_library_age => 20 },
    },
    {
        event_version => 'guidance_log_event_v1', level => 'debug', phase => 'score',
        event => 'library_signals_scored', provider_id => 'library-signals-guidance',
        details => { candidates => 20, signals => 54, queried => 0, cached => 20 },
    },
], { host => 'fixture' });
ok(
    scalar(grep {
        $_->[1] eq 'Library Signals sources: play-count=Alternative Play Count, last-played=Alternative Play Count, library-age=Lyrion'
    } @{$Slim::Utils::Log::LOGGER->{lines}}),
    'native provenance event is rendered in the provider log category',
);
ok(
    scalar(grep {
        $_->[1] eq 'Library Signals prepared: candidates=20, play-count known=18, last-played known=17, library-age known=20'
    } @{$Slim::Utils::Log::LOGGER->{lines}}),
    'native preparation summary is rendered in the provider log category',
);
ok(
    scalar(grep {
        $_->[1] eq 'Library Signals scoring: candidates=20, signals=54, database queried=0, cache hits=20'
    } @{$Slim::Utils::Log::LOGGER->{lines}}),
    'native score event renders bounded debug diagnostics',
);

done_testing;
