package Plugins::LibrarySignals::Provider;

use strict;
use warnings;
use Config qw(%Config);
use Digest::SHA qw(sha256_hex);
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
use File::Basename qw(dirname);
use File::Spec::Functions qw(catfile);
use File::Spec ();
use File::Temp ();
use JSON::PP qw(encode_json);
use Slim::Utils::Prefs;

my $prefs = Slim::Utils::Prefs::preferences('plugin.guidancelibrarysignals');
my $log;
my $exact_credit_index_manager;

sub _request_exact_credit_index {
    my ($program, $request) = @_;
    return unless ref($request) eq 'HASH';
    require Plugins::LibrarySignals::ExactCreditIndexManager;
    $exact_credit_index_manager ||= Plugins::LibrarySignals::ExactCreditIndexManager->new(
        on_failure => sub { _log_warning('Library Signals: exact-credit index preparation failed: ' . $_[0]) },
    );
    return ref($request->{live_sources}) eq 'HASH'
        ? $exact_credit_index_manager->request_live_observed(%$request, program => $program)
        : $exact_credit_index_manager->request(%$request, program => $program);
}

sub shutdown_exact_credit_index {
    $exact_credit_index_manager->shutdown if $exact_credit_index_manager;
    undef $exact_credit_index_manager;
    return;
}

sub _index_cache_directory {
    require Slim::Utils::OSDetect;
    require File::Path;
    my $root = Slim::Utils::OSDetect::dirsFor('cache') || return;
    my $directory = catfile($root, 'LibrarySignals', 'exact-credit');
    File::Path::make_path($directory) unless -d $directory;
    return -d $directory ? $directory : undef;
}

my %FACTORY_DEFAULTS = (
    playcount_influence => 0,
    album_playcount_influence => 0,
    artist_playcount_influence => 0,
    last_played_influence => 0,
    album_last_played_influence => 0,
    artist_last_played_influence => 0,
    artist_identity_mode => 'follow_lab',
    last_played_horizon_days => 180,
    library_age_influence => 0,
    library_age_horizon_days => 365,
    use_alternative_play_count => 0,
    settings_revision => 1,
);

my %RANGES = (
    playcount_influence => [-100, 100],
    album_playcount_influence => [-100, 100],
    artist_playcount_influence => [-100, 100],
    last_played_influence => [-100, 100],
    album_last_played_influence => [-100, 100],
    artist_last_played_influence => [-100, 100],
    last_played_horizon_days => [30, 1825],
    library_age_influence => [-100, 100],
    library_age_horizon_days => [30, 3650],
);

sub init_preferences {
    $prefs->init({%FACTORY_DEFAULTS});
}

sub init_logging {
    return $log if $log;
    return unless eval { require Slim::Utils::Log; 1 };
    $log = Slim::Utils::Log->addLogCategory({
        category => 'plugin.guidancelibrarysignals',
        defaultLevel => 'WARN',
        description => 'PLUGIN_LIBRARYSIGNALS_NAME',
    });
    return $log;
}

sub guidance_provider_descriptor_v1 {
    my $lab_available = _lab_available();
    return {
        protocol_version => 1,
        provider_id => 'library-signals',
        display_name => 'Bliss Guidance: Library Signals',
        settings_uri => 'plugins/LibrarySignals/settings/librarysignals.html',
        capabilities => [qw(play_count last_played library_age)],
        scopes => ['global_candidate'],
        settings_schema_version => 3,
        presentation => {listening_history_logging=>{
            channels=>{map { $_=>$_ } qw(playcount last_played library_age album_playcount
                artist_playcount album_last_played artist_last_played)},
            controls=>{map { $_=>$_ } qw(playcount_influence last_played_influence library_age_influence
                album_playcount_influence artist_playcount_influence album_last_played_influence
                artist_last_played_influence last_played_horizon_days library_age_horizon_days)},
            families=>{listening_playcount=>'listening_playcount', listening_last_played=>'listening_last_played'},
        }},
        controls => [
            (_alternative_play_count_available() ? ({
                key => 'use_alternative_play_count', type => 'boolean', factory_default => 0,
                host_overridable => 1, group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED',
                group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED_DESC',
                label_token => 'GUIDANCE_LIBRARY_SIGNALS_USE_APC',
                help_token => 'GUIDANCE_LIBRARY_SIGNALS_USE_APC_DESC',
            }) : ()),
            { %{_control('last_played_horizon_days', 'integer', 30, 1825, 180, undef, 'number')}, group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED', group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED_DESC' },
            (map { +{ %$_, group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_TRACKS', group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_TRACKS_DESC' } } (
                _control('playcount_influence', 'integer', -100, 100, 0, 'playcount', 'slider'),
                _control('last_played_influence', 'integer', -100, 100, 0, 'last_played', 'slider'),
                _control('library_age_influence', 'integer', -100, 100, 0, 'library_age', 'slider'),
                _control('library_age_horizon_days', 'integer', 30, 3650, 365, undef, 'number'),
            )),
            (map { +{ %$_, group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ALBUMS', group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ALBUMS_DESC' } } (
                _control('album_playcount_influence', 'integer', -100, 100, 0, 'album_playcount', 'slider'),
                _control('album_last_played_influence', 'integer', -100, 100, 0, 'album_last_played', 'slider'),
            )),
            {
                key => 'artist_identity_mode', type => 'enum',
                group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS',
                group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS_DESC',
                values => [($lab_available ? ('follow_lab') : ()), qw(shared_artist primary_artist)],
                (!$lab_available ? (unavailable_value_fallbacks => { follow_lab => 'shared_artist' }) : ()),
                (!$lab_available ? (unavailable_value_fallback_tokens => { follow_lab => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY_FALLBACK' }) : ()),
                option_labels => {
                    ($lab_available ? (follow_lab => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY_FOLLOW_LAB') : ()),
                    shared_artist => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY_SHARED',
                    primary_artist => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY_PRIMARY',
                },
                factory_default => $lab_available ? 'follow_lab' : 'shared_artist',
                host_overridable => 1,
                label_token => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY',
                help_token => 'GUIDANCE_LIBRARY_SIGNALS_ARTIST_IDENTITY_DESC',
            },
            (map { +{ %$_, group_label_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS', group_description_token => 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS_DESC' } } (
                _control('artist_playcount_influence', 'integer', -100, 100, 0, 'artist_playcount', 'slider'),
                _control('artist_last_played_influence', 'integer', -100, 100, 0, 'artist_last_played', 'slider'),
            )),
        ],
        native_spi => {
            provider_id => 'library-signals-guidance',
            realtime_score_deadline_ms => 500,
            spi_version => 3,
            protocol => 'bliss-guidance-jsonl-v3',
            channels => {
                play_count => 'playcount',
                last_played => 'last_played',
                library_age => 'library_age',
                album_play_count => 'album_playcount',
                artist_play_count => 'artist_playcount',
                album_last_played => 'album_last_played',
                artist_last_played => 'artist_last_played',
            },
            artifact_kinds => ['eligible-candidate-identities-v1', 'lyrion-track-identities-v1'],
            resource_kinds => ['lms-persist-sqlite-v1', 'lms-catalogue-sqlite-v1',
                'lyrion-track-identities-sqlite-v1', 'bliss-analysis-sqlite-v1'],
        },
    };
}

sub _control {
    my ($key, $type, $minimum, $maximum, $factory_default, $guidance_channel, $render_as) = @_;
    my $token = uc($key);
    return {
        key => $key,
        type => $type,
        minimum => $minimum,
        maximum => $maximum,
        factory_default => $factory_default,
        host_overridable => 1,
        (defined $guidance_channel ? (guidance_channel => $guidance_channel) : ()),
        (defined $guidance_channel ? (guidance_combination => $guidance_channel eq 'library_age'
            ? 'independent' : 'bounded_family') : ()),
        (defined $render_as ? (render_as => $render_as) : ()),
        label_token => 'GUIDANCE_LIBRARY_SIGNALS_' . $token,
        help_token => 'GUIDANCE_LIBRARY_SIGNALS_' . $token . '_DESC',
    };
}

sub guidance_provider_defaults_v1 {
    init_preferences();
    my %defaults;
    for my $key (keys %RANGES) {
        my ($minimum, $maximum) = @{$RANGES{$key}};
        my $value = $prefs->get($key);
        $value = $FACTORY_DEFAULTS{$key} unless defined $value;
        $value = int($value);
        $value = $minimum if $value < $minimum;
        $value = $maximum if $value > $maximum;
        $defaults{$key} = $value;
    }
    $defaults{settings_revision} = int(
        $prefs->get('settings_revision') || $FACTORY_DEFAULTS{settings_revision}
    );
    $defaults{use_alternative_play_count} =
        $prefs->get('use_alternative_play_count') ? 1 : 0;
    my $artist_mode = $prefs->get('artist_identity_mode') || 'follow_lab';
    $artist_mode = 'shared_artist' if $artist_mode eq 'follow_lab' && !_lab_available();
    $artist_mode = 'shared_artist' unless $artist_mode =~ /^(?:follow_lab|shared_artist|primary_artist)$/;
    $defaults{artist_identity_mode} = $artist_mode;
    return \%defaults;
}

sub guidance_provider_status_v1 {
    my $program = _program_path();
    my $apc_available = _alternative_play_count_available();
    my $apc_configured = $prefs->get('use_alternative_play_count') ? 1 : 0;
    my %apc_status = (
        alternative_play_count_available => $apc_available,
        alternative_play_count_configured => $apc_configured,
        alternative_play_count_fallback => $apc_configured && !$apc_available ? 1 : 0,
        effective_default_fallbacks => (!_lab_available()
            && ($prefs->get('artist_identity_mode') || 'follow_lab') eq 'follow_lab')
                ? { artist_identity_mode => 'follow_lab' } : {},
    );
    return {
        %apc_status,
        available => 0,
        reason => 'native_binary_missing',
        program => '',
        persist_db => '',
    } unless -x $program;

    my $version = _binary_version($program);
    return {
        %apc_status,
        available => 0,
        reason => 'native_binary_incompatible',
        program => $program,
        persist_db => '',
    } unless $version =~ /"provider_id"\s*:\s*"library-signals-guidance"/
        && $version =~ /"spi_version"\s*:\s*3/;

    my $persist_db = _persist_db();
    return {
        %apc_status,
        available => 0,
        reason => 'persist_db_unavailable',
        program => $program,
        persist_db => '',
    } unless $persist_db && -r $persist_db;

    return {
        %apc_status,
        available => 1,
        reason => '',
        program => $program,
        persist_db => $persist_db,
        version => $version,
    };
}

sub _job_artifact_root {
    return Slim::Utils::Prefs::preferences('server')->get('cachedir') || File::Spec->tmpdir();
}

sub guidance_provider_acquire_artifacts_v1 {
    my ($resolved_policy, $trusted_context, $callback) = @_;
    # File-backed jobs already have an identity artifact. The host retains
    # ownership; native preparation still verifies its digest and contents.
    if (ref($trusted_context) eq 'HASH' && exists $trusted_context->{candidate_identity_artifact}) {
        my $file = $trusted_context->{candidate_identity_artifact};
        return $callback->({available=>0, artifacts=>[], diagnostic=>'invalid host candidate inventory'})
            unless ref($file) eq 'HASH'
                && ($file->{kind} || '') eq 'eligible-candidate-identities-v1'
                && !ref($file->{path}) && ($file->{path} || '') =~ /\A[^\0]+\z/
                && !ref($file->{sha256}) && ($file->{sha256} || '') =~ /\A[0-9a-f]{64}\z/;
        return $callback->({available=>1, artifacts=>[], diagnostic=>''});
    }
    my $candidates = ref($trusted_context) eq 'HASH' ? $trusted_context->{candidates} : undef;
    return $callback->({available=>0, artifacts=>[], diagnostic=>'frozen candidate identities are unavailable'})
        unless ref($candidates) eq 'ARRAY';
    my (@identities, %seen);
    for my $candidate (@$candidates) {
        return $callback->({available=>0, artifacts=>[], diagnostic=>'invalid frozen candidate identity'})
            unless ref($candidate) eq 'HASH' && defined($candidate->{candidate_id}) && !ref($candidate->{candidate_id})
                && length($candidate->{candidate_id}) && index($candidate->{candidate_id}, "\0") < 0
                && defined($candidate->{lms_urlmd5}) && !ref($candidate->{lms_urlmd5})
                && $candidate->{lms_urlmd5} =~ /\A[0-9a-f]{32}\z/i && !$seen{$candidate->{candidate_id}}++;
        push @identities, {candidate_id=>"$candidate->{candidate_id}", lms_urlmd5=>"$candidate->{lms_urlmd5}"};
    }
    my $bytes = JSON::PP->new->utf8->canonical->encode({schema_version=>1,
        schema_identity=>'eligible-candidate-identities-v1', candidates=>\@identities});
    my $directory = eval { File::Temp::tempdir('library-signals-job-XXXXXXXX', DIR=>_job_artifact_root()) };
    return $callback->({available=>0, artifacts=>[], diagnostic=>'cannot create private identity artifact directory'}) unless $directory;
    my $path = catfile($directory, 'eligible-candidate-identities.json');
    my $released = 0;
    my $release = sub {
        return 1 if $released;
        unlink($path) or die 'cannot remove private identity artifact' if -e $path || -l $path;
        rmdir($directory) or die 'cannot remove private identity artifact directory';
        $released = 1;
        return 1;
    };
    my $fh;
    unless (sysopen($fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0600)) {
        $release->();
        return $callback->({available=>0, artifacts=>[], diagnostic=>'cannot create private identity artifact'});
    }
    binmode $fh;
    my $written = print {$fh} $bytes;
    my $closed = close $fh;
    unless ($written && $closed) {
        $release->();
        return $callback->({available=>0, artifacts=>[], diagnostic=>'cannot write private identity artifact'});
    }
    return $callback->({available=>1, artifacts=>[{kind=>'eligible-candidate-identities-v1', path=>$path,
        sha256=>sha256_hex($bytes)}], artifact_lease_v1=>{durable=>1, guard=>{directory=>$directory}, release=>$release}});
}

sub guidance_provider_native_spi_config_v1 {
    my ($resolved_policy, $trusted_job_context) = @_;
    $resolved_policy ||= {};
    $trusted_job_context ||= {};
    my $status = guidance_provider_status_v1();
    die 'Library signals provider is unavailable: ' . ($status->{reason} || 'unknown')
        unless $status->{available};

    my $artifact = $trusted_job_context->{candidate_identity_artifact};
    if (ref($artifact) ne 'HASH' && ref($trusted_job_context->{provider_artifacts}) eq 'ARRAY') {
        ($artifact) = grep { ref($_) eq 'HASH' && ($_->{kind} || '') eq 'eligible-candidate-identities-v1' }
            @{$trusted_job_context->{provider_artifacts}};
    }
    die 'Library signals requires a trusted candidate identity artifact'
        unless ref($artifact) eq 'HASH' && $artifact->{path} && $artifact->{sha256};
    die 'Library signals candidate identity artifact must be eligible-candidate-identities-v1'
        unless ($artifact->{kind} || 'eligible-candidate-identities-v1')
            eq 'eligible-candidate-identities-v1';

    my $defaults = guidance_provider_defaults_v1();
    my $effective = _effective_policy($resolved_policy, $defaults);
    my $as_of = $trusted_job_context->{as_of_unix_seconds};
    die 'Library signals requires a frozen non-negative as_of_unix_seconds'
        unless defined $as_of && $as_of =~ /^\d+$/;

    my $use_apc = $effective->{use_alternative_play_count}
        && $status->{alternative_play_count_available};
    if ($effective->{use_alternative_play_count} && !$use_apc) {
        _log_warning('Library Signals: Alternative Play Count is unavailable; using Lyrion listening history');
    }
    my $artist_aggregate_enabled = $effective->{artist_playcount_influence}
        || $effective->{artist_last_played_influence};
    my $artist_mode = $artist_aggregate_enabled
        ? _resolve_artist_identity($effective->{artist_identity_mode}) : 'shared_artist';
    my $index_bundle;
    my $index_request = $trusted_job_context->{exact_credit_index_request};
    my $omit_optional_index = $trusted_job_context->{disable_exact_credit_index_v1}
        || $trusted_job_context->{omit_optional_resource_v1};
    if (!$omit_optional_index && !ref($index_request) && $artist_aggregate_enabled && defined($artist_mode)
        && $artist_mode eq 'exact_bliss_credit' && $trusted_job_context->{realtime_budget_ms}
        && $trusted_job_context->{bounded_signal_families_v1}) {
        my $identity = $trusted_job_context->{track_identity_snapshot} || '';
        my $bliss = _bliss_analysis_db();
        my $catalogue = _catalogue_db();
        if ($identity && -r $identity && $bliss && -r $bliss && $catalogue && -r $catalogue) {
            my $directory = eval { _index_cache_directory() };
            $index_request = { directory => $directory, live_sources => {
                identities => $identity, bliss => $bliss, catalogue => $catalogue,
            } } if $directory;
        }
    }
    if (!$omit_optional_index && $artist_aggregate_enabled && defined($artist_mode) && $artist_mode eq 'exact_bliss_credit'
        && ref($index_request) eq 'HASH') {
        my $result = eval { _request_exact_credit_index($status->{program}, $index_request) };
        if (ref($result) eq 'HASH' && ($result->{state} || '') eq 'ready'
            && ref($result->{source_guard}) && ref($result->{is_current}) eq 'CODE'
            && eval { $result->{is_current}->() }
            && ref($result->{artifact}) eq 'HASH' && ref($result->{sources}) eq 'HASH') {
            my $valid = 1;
            for my $item ($result->{artifact}, map { $result->{sources}{$_} } qw(identities bliss catalogue)) {
                $valid = 0 unless ref($item) eq 'HASH' && $item->{path} && -r $item->{path}
                    && ($item->{sha256} || '') =~ /\A[0-9a-f]{64}\z/;
            }
            $index_bundle = $result if $valid;
        }
    }
    my $identity_snapshot = $trusted_job_context->{track_identity_snapshot} || '';
    my $identity_sha256 = $trusted_job_context->{track_identity_snapshot_sha256} || '';
    my $bliss_database = defined($artist_mode) && $artist_mode eq 'exact_bliss_credit'
        ? _bliss_analysis_db() : '';
    # An index may be used only while the host retains and validates its lease.
    if ($index_bundle
        && ref($trusted_job_context->{register_freshness_lease_v1}) eq 'CODE'
        && eval { $trusted_job_context->{register_freshness_lease_v1}->({
            guard => $index_bundle->{source_guard}, is_current => $index_bundle->{is_current},
            retry_without_optional_resource_v1 => 1,
        }) }) {
        $identity_snapshot = $index_bundle->{sources}{identities}{path};
        $identity_sha256 = $index_bundle->{sources}{identities}{sha256};
        $bliss_database = $index_bundle->{sources}{bliss}{path};
    } else {
        undef $index_bundle;
    }
    my $artist_mode_unavailable = $artist_aggregate_enabled && (
        !defined($artist_mode) || ($artist_mode eq 'exact_bliss_credit'
            && (!$identity_snapshot || !-r $identity_snapshot || $identity_sha256 !~ /^[0-9a-f]{64}$/i || !$bliss_database || !-r $bliss_database
                || (($trusted_job_context->{realtime_budget_ms} || 0) > 0 && !$index_bundle)))
    );
    if ($artist_mode_unavailable) {
        my $reason = defined($artist_mode) && $artist_mode eq 'exact_bliss_credit' && ($trusted_job_context->{realtime_budget_ms} || 0) > 0
            ? 'exact Bliss-credit aggregation is disabled under a real-time budget'
            : 'the selected artist identity cannot be aggregated with the available inputs';
        _log_warning("Library Signals: $reason; artist guidance is unavailable for this request");
        $artist_aggregate_enabled = 0;
    }
    my $aggregate_enabled = $artist_aggregate_enabled || $effective->{album_playcount_influence}
        || $effective->{album_last_played_influence};
    if ($aggregate_enabled && !$trusted_job_context->{bounded_signal_families_v1}) {
        _log_warning('Library Signals: aggregate guidance is unavailable because this host does not advertise bounded signal families');
        $aggregate_enabled = 0;
    }
    my $catalogue = $aggregate_enabled ? _catalogue_db() : '';
    $catalogue = $index_bundle->{sources}{catalogue}{path} if $index_bundle && $aggregate_enabled;
    if ($aggregate_enabled && (!$catalogue || !-r $catalogue)) {
        _log_warning('Library Signals: the Lyrion catalogue is unavailable; aggregate guidance is disabled for this request');
        $aggregate_enabled = 0;
    }
    my $lean_index = $aggregate_enabled && $artist_aggregate_enabled && $index_bundle
        && ($trusted_job_context->{realtime_budget_ms} || 0) > 0;
    my $config = {
        id => 'library-signals-guidance',
        spi_version => 3,
        program => $status->{program},
        options => {
            as_of_unix_seconds => 0 + $as_of,
            listening_history_source => $use_apc
                ? 'alternative_play_count' : 'lyrion',
            last_played_horizon_days => $effective->{last_played_horizon_days},
            library_age_horizon_days => $effective->{library_age_horizon_days},
            diagnostic_level => _diagnostic_level(),
            ($aggregate_enabled ? (aggregate_identity_mode => $artist_aggregate_enabled ? $artist_mode : 'shared_artist') : ()),
            ($aggregate_enabled && $artist_mode_unavailable ? (omit_artist_aggregates => 1) : ()),
            ($lean_index ? (exact_credit_index_source_hashes_v1 => {
                identities => $index_bundle->{sources}{identities}{sha256},
                bliss => $index_bundle->{sources}{bliss}{sha256},
            }) : ()),
        },
        artifacts => [{
            kind => 'eligible-candidate-identities-v1',
            path => $artifact->{path},
            sha256 => $artifact->{sha256},
        }, ($lean_index ? (
            { kind => 'lms-catalogue-snapshot-v1', %{$index_bundle->{sources}{catalogue}} },
            { kind => 'exact-credit-index-v1', %{$index_bundle->{artifact}} },
        ) : $aggregate_enabled && $artist_aggregate_enabled && $artist_mode eq 'exact_bliss_credit' ? ({
            kind => 'lyrion-track-identities-v1', path => $identity_snapshot, sha256 => lc($identity_sha256),
        }, ($index_bundle ? (
            { kind => 'bliss-analysis-snapshot-v1', %{$index_bundle->{sources}{bliss}} },
            { kind => 'lms-catalogue-snapshot-v1', %{$index_bundle->{sources}{catalogue}} },
            { kind => 'exact-credit-index-v1', %{$index_bundle->{artifact}} },
        ) : ())) : ())],
        resources => [{
            kind => 'lms-persist-sqlite-v1',
            path => $status->{persist_db},
            access => 'read_only',
        }, ($aggregate_enabled ? ({ kind => 'lms-catalogue-sqlite-v1', path => $catalogue, access => 'read_only' }) : ()),
        ($aggregate_enabled && $artist_aggregate_enabled && $artist_mode eq 'exact_bliss_credit' && !$lean_index ? (
            { kind => 'lyrion-track-identities-sqlite-v1', path => $identity_snapshot, access => 'read_only' },
            { kind => 'bliss-analysis-sqlite-v1', path => $bliss_database, access => 'read_only' },
        ) : ())],
        timeout_ms => $aggregate_enabled ? 30000 : 5000,
    };
    my $lease = $trusted_job_context->{provider_artifact_lease_v1};
    if (defined $lease) {
        my $register = $trusted_job_context->{register_resource_lease_v1};
        die 'Library Signals artifact requires a durable host lease'
            unless ref($lease) eq 'HASH' && $lease->{durable} && ref($lease->{guard})
                && ref($lease->{release}) eq 'CODE' && ref($register) eq 'CODE';
        my @guards = ($lease->{guard}, ($index_bundle ? $index_bundle->{source_guard} : ()));
        die 'Cannot register Library Signals artifact lease' unless $register->({durable=>1,
            guard=>\@guards, release=>$lease->{release}, resources=>[], artifacts=>$config->{artifacts}});
    }
    return $config;
}

sub guidance_provider_log_events_v1 {
    my ($events, $context) = @_;
    for my $event (@{ref($events) eq 'ARRAY' ? $events : []}) {
        next unless ref($event) eq 'HASH';
        my $message = _render_log_event($event);
        next unless length $message;
        my $level = $event->{level} || 'warning';
        $level eq 'debug' ? _log_debug($message)
            : $level eq 'info' ? _log_info($message)
            : $level eq 'error' ? _log_error($message)
            : _log_warning($message);
    }
    return 1;
}

sub _render_log_event {
    my $event = shift;
    my $name = $event->{event} || '';
    my $details = ref($event->{details}) eq 'HASH' ? $event->{details} : {};
    if ($name eq 'library_signals_prepare_started') {
        return sprintf('Library Signals: preparing signals for %d candidate tracks',
            $details->{candidates} || $event->{result_count} || 0);
    }
    if ($name eq 'library_signals_sources') {
        my $sources = ref($details->{source_by_channel}) eq 'HASH'
            ? $details->{source_by_channel} : {};
        return sprintf('Library Signals sources: play-count=%s, last-played=%s, library-age=%s',
            _source_label($sources->{playcount}),
            _source_label($sources->{last_played}),
            _source_label($sources->{library_age}));
    }
    if ($name eq 'library_signals_prepared') {
        return sprintf('Library Signals prepared: candidates=%d, play-count known=%d, last-played known=%d, library-age known=%d',
            $event->{result_count} || 0, $details->{known_playcounts} || 0,
            $details->{known_last_played} || 0, $details->{known_library_age} || 0);
    }
    return 'Library Signals request JSON: ' . _safe_json($details->{request})
        if $name eq 'library_signals_request_json';
    if ($name eq 'library_signals_database_lookup') {
        return sprintf('Library Signals database lookup: queried=%d, cache hits=%d, batches=%d, elapsed=%d ms',
            $details->{queried} || 0, $details->{cached} || 0,
            $details->{batches} || 0, $details->{elapsed_ms} || 0);
    }
    return 'Library Signals result JSON: ' . _safe_json($details->{result})
        if $name eq 'library_signals_result_json';
    if ($name eq 'library_signals_scored') {
        return sprintf('Library Signals scoring: candidates=%d, signals=%d, database queried=%d, cache hits=%d',
            $details->{candidates} || 0, $details->{signals} || $event->{result_count} || 0,
            $details->{queried} || 0, $details->{cached} || 0);
    }
    return '';
}

sub _source_label {
    my $source = shift || '';
    return 'Alternative Play Count' if $source eq 'alternative_play_count';
    return 'Lyrion' if $source eq 'lyrion';
    return $source || 'unknown';
}

sub _diagnostic_level {
    my $logger = init_logging();
    return 'warning' unless $logger;
    return 'debug' if eval { $logger->is_debug };
    return 'info' if eval { $logger->is_info };
    return 'warning';
}

sub _safe_json {
    my $value = shift;
    return '{}' unless defined $value;
    my $json = eval { encode_json($value) } || '{}';
    return length($json) > 16384 ? substr($json, 0, 16384) . '...' : $json;
}

sub _log_debug { my $logger = init_logging(); $logger->debug($_[0]) if $logger && eval { $logger->is_debug }; }
sub _log_info { my $logger = init_logging(); $logger->info($_[0]) if $logger && eval { $logger->is_info }; }
sub _log_warning { my $logger = init_logging(); $logger->warn($_[0]) if $logger; }
sub _log_error { my $logger = init_logging(); $logger->error($_[0]) if $logger; }

sub _alternative_play_count_available {
    return 0 unless eval { require Slim::Utils::PluginManager; 1 };
    return scalar grep { $_ eq 'Plugins::AlternativePlayCount::Plugin' }
        Slim::Utils::PluginManager->enabledPlugins();
}

sub _lab_available {
    return 0 unless eval { require Slim::Utils::PluginManager; 1 };
    return scalar grep { $_ eq 'Plugins::BlissMixerLab::Plugin' }
        Slim::Utils::PluginManager->enabledPlugins();
}

sub _lab_artist_mode {
    return Slim::Utils::Prefs::preferences('plugin.blissmixerlab')->get('artist_repeat_mode');
}

sub _resolve_artist_identity {
    my $mode = shift || 'shared_artist';
    if ($mode eq 'follow_lab') {
        $mode = _lab_available() ? (_lab_artist_mode() || 'shared_artist') : 'shared_artist';
        $mode = 'shared_artist'
            unless $mode =~ /^(?:shared_artist|primary_artist|exact_bliss_credit)$/;
    }
    return undef unless $mode =~ /^(?:shared_artist|primary_artist|exact_bliss_credit)$/;
    return $mode;
}

sub _effective_policy {
    my ($policy, $defaults) = @_;
    my %effective;
    for my $key (keys %RANGES) {
        my ($minimum, $maximum) = @{$RANGES{$key}};
        my $value = exists $policy->{$key} ? $policy->{$key} : $defaults->{$key};
        die "Invalid library-signals value for $key"
            unless defined $value && $value =~ /^-?\d+$/;
        $value = int($value);
        die "Out-of-range library-signals value for $key"
            if $value < $minimum || $value > $maximum;
        $effective{$key} = $value;
    }
    my $apc_value = exists $policy->{use_alternative_play_count}
        ? $policy->{use_alternative_play_count}
        : $defaults->{use_alternative_play_count};
    die 'Invalid library-signals value for use_alternative_play_count'
        unless defined $apc_value && $apc_value =~ /^(?:0|1)$/;
    $effective{use_alternative_play_count} = $apc_value ? 1 : 0;
    my $identity = exists $policy->{artist_identity_mode} ? $policy->{artist_identity_mode} : $defaults->{artist_identity_mode};
    die 'Invalid library-signals artist identity mode'
        unless defined $identity && $identity =~ /^(?:follow_lab|shared_artist|primary_artist)$/;
    $effective{artist_identity_mode} = $identity;
    return \%effective;
}

sub _program_path {
    my $directory = dirname(__FILE__);
    my $platform = _platform();
    my $name = $^O eq 'MSWin32'
        ? 'bliss-guidance-library-signals.exe'
        : 'bliss-guidance-library-signals';
    return catfile($directory, 'Bin', $platform, $name);
}

sub _platform {
    return 'windows' if $^O eq 'MSWin32';
    return 'mac' if $^O eq 'darwin';
    my $arch = lc($Config{archname} || '');
    return 'aarch64-linux' if $arch =~ /(?:aarch64|arm64)/;
    return 'armhf-linux' if $arch =~ /(?:armv6|armv7|armhf|gnueabihf)/;
    return 'x86_64-linux';
}

sub _binary_version {
    my $program = shift;
    my $quoted = $program;
    $quoted =~ s/"/\\"/g;
    return eval { qx("$quoted" version --json) } || '';
}

sub _persist_db {
    return eval {
        require Slim::Utils::SQLiteHelper;
        Slim::Utils::SQLiteHelper->dbFile('persist.db', 'persistent');
    } || '';
}

sub _catalogue_db {
    return eval {
        require Slim::Utils::SQLiteHelper;
        Slim::Utils::SQLiteHelper->dbFile();
    } || '';
}

sub _bliss_analysis_db {
    my $dir = eval { Slim::Utils::Prefs::dir() } || '';
    return length($dir) ? catfile($dir, 'bliss.db') : '';
}

1;
