use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Digest::SHA qw(sha256_hex);
use JSON::PP qw(encode_json decode_json);
use IPC::Open3;
use IO::Handle;
use Symbol qw(gensym);
use Time::HiRes qw(time sleep);

BEGIN {
    plan skip_all => 'set BLISS_EXACT_CREDIT_NATIVE to the native provider binary' unless $ENV{BLISS_EXACT_CREDIT_NATIVE};
    if (my $root = $ENV{BLISS_TEST_LMS_CPAN}) {
        require Config;
        my ($version) = $Config::Config{version} =~ /^(\d+\.\d+)/;
        unshift @INC, "$root/arch/$version/$Config::Config{archname}", "$root/arch/$version", $root;
    }
    eval { require DBI; require DBD::SQLite; require Proc::Background; 1 }
        or plan skip_all => 'DBI, DBD::SQLite and Proc::Background are required';
    package Slim::Utils::Timers;
    sub setTimer { 1 }
    sub killTimers { 1 }
    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    if ($ENV{BLISS_TEST_LAB_ADAPTER}) {
        package TestProviderPrefs;
        sub get { return undef }
        sub init { return }
        package Slim::Utils::Prefs;
        sub preferences { return bless {}, 'TestProviderPrefs' }
        $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    }
}

require './LibrarySignals/ExactCreditSourceGuard.pm';
$INC{'Plugins/LibrarySignals/ExactCreditSourceGuard.pm'} = $INC{'./LibrarySignals/ExactCreditSourceGuard.pm'};
require './LibrarySignals/ExactCreditArtifactLease.pm';
$INC{'Plugins/LibrarySignals/ExactCreditArtifactLease.pm'} = $INC{'./LibrarySignals/ExactCreditArtifactLease.pm'};
require './LibrarySignals/ExactCreditIndexWorker.pm';
$INC{'Plugins/LibrarySignals/ExactCreditIndexWorker.pm'} = $INC{'./LibrarySignals/ExactCreditIndexWorker.pm'};
require './LibrarySignals/ExactCreditIndexManager.pm';

my $dir = tempdir(CLEANUP => 1);
my %paths = map { $_ => File::Spec->catfile($dir, "$_.sqlite") } qw(identities bliss catalogue persist);
my $real = $ENV{BLISS_TEST_REAL_SOURCES} ? 1 : 0;
if ($real) {
    %paths = (identities => $ENV{BLISS_TEST_IDENTITY_DB}, bliss => $ENV{BLISS_TEST_BLISS_DB},
        catalogue => $ENV{BLISS_TEST_CATALOGUE_DB}, persist => $ENV{BLISS_TEST_PERSIST_DB});
    BAIL_OUT('all real source paths must be readable') if grep { !defined($_) || !-r $_ } values %paths;
} else {
my $catalogue = DBI->connect('dbi:SQLite:dbname=' . $paths{catalogue}, '', '', { RaiseError => 1, PrintError => 0 });
$catalogue->do('CREATE TABLE tracks(id INTEGER PRIMARY KEY,urlmd5 TEXT,album INTEGER,primary_artist INTEGER)');
$catalogue->do('CREATE INDEX tracks_url ON tracks(urlmd5)');
$catalogue->do('CREATE INDEX tracks_album ON tracks(album)');
$catalogue->do('CREATE TABLE contributors(id INTEGER PRIMARY KEY,musicbrainz_id TEXT)');
$catalogue->do('CREATE TABLE contributor_track(track INTEGER,contributor INTEGER,role INTEGER)');
$catalogue->do('CREATE INDEX contributor_track_track ON contributor_track(track)');
$catalogue->do('CREATE INDEX contributor_track_contributor ON contributor_track(contributor)');
$catalogue->do(q{WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<65000) INSERT INTO tracks SELECT x,printf('url-%06d',x),x/12,x/100 FROM n});
$catalogue->do('INSERT INTO contributor_track SELECT id,primary_artist,1 FROM tracks');
for my $key (qw(identities bliss persist)) {
    $catalogue->do("ATTACH DATABASE ? AS $key", undef, $paths{$key});
}
$catalogue->do('CREATE TABLE identities.track_identity(database_file TEXT PRIMARY KEY,lms_track_id INTEGER,lms_urlmd5 TEXT)');
$catalogue->do('INSERT INTO identities.track_identity SELECT urlmd5,id,urlmd5 FROM tracks');
$catalogue->do('CREATE TABLE bliss.TracksV2(File TEXT PRIMARY KEY,Artist TEXT)');
$catalogue->do(q{INSERT INTO bliss.TracksV2 SELECT urlmd5,printf('Artist %d',primary_artist) FROM tracks});
$catalogue->do('CREATE TABLE persist.tracks_persistent(urlmd5 TEXT PRIMARY KEY,playCount INTEGER,lastPlayed INTEGER,added INTEGER)');
$catalogue->do('INSERT INTO persist.tracks_persistent SELECT urlmd5,id%30,id*100,id*50 FROM tracks');
$catalogue->do('CREATE TABLE persist.alternativeplaycount(urlmd5 TEXT PRIMARY KEY,playCount INTEGER,lastPlayed INTEGER)');
$catalogue->do('INSERT INTO persist.alternativeplaycount SELECT urlmd5,(id+7)%40,id*80 FROM tracks');
if ($ENV{BLISS_BENCH_REALISTIC_SIZE}) {
    for my $item (['main', 190], ['identities', 50], ['bliss', 30]) {
        my ($schema, $megabytes) = @$item;
        $catalogue->do("CREATE TABLE $schema.benchmark_padding (data BLOB)");
        $catalogue->do("INSERT INTO $schema.benchmark_padding VALUES (zeroblob(?))", undef, $megabytes * 1024 * 1024);
    }
}
$catalogue->disconnect;
}

my $manager = Plugins::LibrarySignals::ExactCreditIndexManager->new;
my %request = (program => $ENV{BLISS_EXACT_CREDIT_NATIVE}, directory => $dir,
    live_sources => { map { $_ => $paths{$_} } qw(identities bliss catalogue) });
my $state = $manager->request_live_observed(%request);
my $deadline = time() + 120;
while ($state->{state} eq 'pending' && time() < $deadline) {
    sleep 0.05;
    $manager->_tick;
    $state = $manager->request_live_observed(%request);
}
is($state->{state}, 'ready', 'real native workers snapshot and index 65k tracks') or BAIL_OUT('index not ready');
diag('compact artifact bytes: ' . join(', ', map { $_ . '=' . (-s $state->{sources}{$_}{path}) } qw(identities bliss catalogue)) . ', index=' . (-s $state->{artifact}{path}));
my @urls = $real ? do {
    my $db = DBI->connect('dbi:SQLite:dbname=' . $state->{sources}{catalogue}{path}, '', '', {RaiseError=>1,PrintError=>0,sqlite_open_flags=>1});
    $db->do('ATTACH DATABASE ? AS credit_index', undef, $state->{artifact}{path});
    my $rows = $db->selectcol_arrayref('SELECT t.urlmd5 FROM tracks t JOIN credit_index.track_credit c ON c.track_id=t.id WHERE t.urlmd5 IS NOT NULL AND t.id % 2000 = 0 LIMIT 20');
    $db->disconnect; @$rows;
} : map { sprintf('url-%06d', $_ * 3000) } 1..20;
BAIL_OUT('not enough matched candidate tracks') unless @urls == 20;
my $candidate_path = File::Spec->catfile($dir, 'candidates.json');
my $candidate_json = encode_json({schema_version=>1,schema_identity=>'eligible-candidate-identities-v1',
    candidates=>[map { {candidate_id=>$_,lms_urlmd5=>$_} } @urls]});
open my $fh, '>:raw', $candidate_path or die $!; print {$fh} $candidate_json; close $fh;
my @artifacts = ({kind=>'eligible-candidate-identities-v1',path=>$candidate_path,sha256=>sha256_hex($candidate_json)},
    {kind=>'lyrion-track-identities-v1', %{$state->{sources}{identities}}},
    {kind=>'bliss-analysis-snapshot-v1', %{$state->{sources}{bliss}}},
    {kind=>'lms-catalogue-snapshot-v1', %{$state->{sources}{catalogue}}}, $state->{artifact});
my @resources = map { {kind=>$_->[0],path=>$_->[1],access=>'read_only',consistency=>{kind=>'live'}} } (
    ['lms-persist-sqlite-v1',$paths{persist}], ['lms-catalogue-sqlite-v1',$state->{sources}{catalogue}{path}],
    ['lyrion-track-identities-sqlite-v1',$state->{sources}{identities}{path}], ['bliss-analysis-sqlite-v1',$state->{sources}{bliss}{path}]);
my $started = time();
my ($input, $output); my $error = gensym;
my $pid = open3($input, $output, $error, $ENV{BLISS_EXACT_CREDIT_NATIVE});
$input->autoflush(1);
my $decode_seconds = 0;
sub v3_request {
    my ($request) = @_;
    $request->{spi_version} = 3;
    if ($request->{type} eq 'describe') {
        @$request{qw(protocol supported_scopes supported_host_policies preparation_capabilities aggregation_capabilities)} = (
            'bliss-guidance-jsonl-v3', ['global'], ['bounded_influence'], [], ['bounded_signal_families_v1']);
    } elsif ($request->{type} eq 'prepare') {
        $request->{selected_channels} = [map { +{channel=>$_,policy=>'bounded_influence',weight=>0.5} }
            qw(playcount last_played library_age album_playcount album_last_played artist_playcount artist_last_played)];
    }
    return $request;
}
my $exchange = sub {
    my ($request) = @_;
    print {$input} encode_json(v3_request($request)), "\n";
    my $line = <$output>;
    my $decode_started = time();
    my $response = decode_json($line);
    $decode_seconds = time() - $decode_started;
    return $response;
};
my $describe_started = time();
is($exchange->({type=>'describe',spi_version=>3})->{type}, 'manifest', 'native process describes the SPI');
my $described_at = time();
my $options = {aggregate_identity_mode=>'exact_bliss_credit',as_of_unix_seconds=>1000,
    listening_history_source => $ENV{BLISS_TEST_APC} ? 'alternative_play_count' : 'lyrion'};
my $indexed_options = { %$options, exact_credit_index_source_hashes_v1 => {
    identities => $state->{sources}{identities}{sha256}, bliss => $state->{sources}{bliss}{sha256} } };
my $prepared = $exchange->({type=>'prepare',spi_version=>3,job_id=>'integration',options=>$indexed_options,
    artifacts=>[$artifacts[0],$artifacts[3],$artifacts[4]], resources=>[$resources[0],$resources[1]], anchors=>[]});
is($prepared->{type}, 'prepared', 'native process verifies and prepares the index') or diag(encode_json($prepared));
my $prepared_at = time();
my $scored = $exchange->({type=>'score',spi_version=>3,request_id=>'integration',context=>{scope=>'global',left_anchor_id=>undef,right_anchor_id=>undef,context_track_ids=>[]},candidates=>[map {{candidate_id=>$_,lms_urlmd5=>$_}} @urls]});
my $score_decode_seconds = $decode_seconds;
is($scored->{type}, 'scores', 'native process scores the candidate pool') or diag(encode_json($scored));
my $scored_at = time();
diag(sprintf('65k tracks, 20 candidates: process startup + describe + prepare + score %.3f seconds', $scored_at - $started));
diag(sprintf('stage timings: spawn %.3f s, describe %.3f s, prepare %.3f s, score %.3f s',
    $describe_started - $started, $described_at - $describe_started,
    $prepared_at - $described_at, $scored_at - $prepared_at));
diag(sprintf('provider timings: prepare %s ms, score %s ms; score query batches %s, cache hits %s',
    $prepared->{diagnostics}{details}{elapsed_ms} // 'unknown',
    $scored->{diagnostics}{details}{elapsed_ms} // 'unknown',
    $scored->{diagnostics}{details}{query_batches} // 'unknown',
    $scored->{diagnostics}{details}{cache_hits} // 'unknown'));
my $stages = $prepared->{diagnostics}{details}{prepare_stage_ms} || {};
diag(sprintf('provider preparation: artifact verification %s ms, history aggregation %s ms, candidate lookup %s ms',
    $stages->{artifact_verification} // 'unknown', $stages->{history_aggregation} // 'unknown',
    $stages->{candidate_lookup} // 'unknown'));
diag(sprintf('test harness score response JSON decode %.3f s', $score_decode_seconds));
ok($state->{is_current}->(), 'source generation remains current after scoring');
if ($ENV{BLISS_TEST_MIXER_URL}) {
    require HTTP::Tiny;
    local @ENV{qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY)};
    my $payload = { request_version=>'guidance_host_request_v1',job_id=>'integration',request_id=>'real-pool',deadline_ms=>500,
        provider=>{provider_id=>'library-signals-guidance',program=>$ENV{BLISS_EXACT_CREDIT_NATIVE},argv=>[],options=>$indexed_options,
            artifacts=>[$artifacts[0],$artifacts[3],$artifacts[4]],resources=>[$resources[0],$resources[1]]},
        policy=>{artist_playcount_influence=>-10,artist_last_played_influence=>-10}, anchors=>[],
        context=>{scope=>'global',left_anchor_id=>undef,right_anchor_id=>undef,context_track_ids=>[]},
        candidates=>[map {{candidate_id=>$_,lms_urlmd5=>$_}} @urls] };
    my $started_host = time();
    my $reply = HTTP::Tiny->new(timeout=>5)->post($ENV{BLISS_TEST_MIXER_URL},
        {headers=>{'content-type'=>'application/json'},content=>encode_json($payload)});
    my $response_at = time();
    my $result = eval { decode_json($reply->{content}) };
    my $decoded_at = time();
    if ($ENV{BLISS_PROFILE_JSON_XS}) {
        require JSON::XS;
        my $xs_started = time();
        my $xs_result = JSON::XS::decode_json($reply->{content});
        my $xs_elapsed = time() - $xs_started;
        is_deeply($xs_result, $result, 'test and Lab JSON decoders agree on the mixer response');
        diag(sprintf('Lab JSON::XS response decode %.3f seconds', $xs_elapsed));
    }
    ok($reply->{success} && ref($result) eq 'HASH' && $result->{valid}, 'running mixer completes indexed guidance within its 500 ms deadline')
        or diag('mixer response: ' . ($reply->{status} || '') . ' ' . ($reply->{content} || ''));
    my @artist = ref($result) eq 'HASH' && ref($result->{signals}) eq 'ARRAY'
        ? grep { ($_->{channel} || '') eq 'artist_playcount' } @{$result->{signals}} : ();
    ok(@artist > 0, 'running mixer returns exact-credit artist play-count guidance');
    diag(sprintf('mixer HTTP request %.3f seconds, test response decode %.3f seconds; artist signals %d',
        $response_at - $started_host, $decoded_at - $response_at, scalar @artist));
    if ($ENV{BLISS_TEST_LAB_ADAPTER}) {
        require $ENV{BLISS_TEST_LAB_ADAPTER};
        require $ENV{BLISS_TEST_PROVIDER_PERL};
        no warnings 'redefine';
        local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub { return {available=>1,program=>$ENV{BLISS_EXACT_CREDIT_NATIVE},persist_db=>$paths{persist},alternative_play_count_available=>1} };
        local *Plugins::LibrarySignals::Provider::_request_exact_credit_index = sub { return $state };
        local *Plugins::LibrarySignals::Provider::_resolve_artist_identity = sub { return 'exact_bliss_credit' };
        local *Plugins::LibrarySignals::Provider::_bliss_analysis_db = sub { return $paths{bliss} };
        local *Plugins::LibrarySignals::Provider::_catalogue_db = sub { return $paths{catalogue} };
        local *Plugins::LibrarySignals::Provider::_diagnostic_level = sub { return 'warning' };
        local *Plugins::LibrarySignals::Provider::_log_warning = sub { };
        my @tracks = map { bless {url=>$_}, 'ExactCreditRealTrack' } @urls;
        my $score_result;
        my $policy = {artist_playcount_influence=>-100,artist_last_played_influence=>-10,use_alternative_play_count=>1};
        my $profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider(\@tracks,
            {provider_id=>'library-signals'}, {valid=>1,enabled=>1,effective=>$policy}, 1000, {
                trusted_context=>{exact_credit_index_request=>{}},
                host_capabilities=>sub {{bounded_signal_families_v1=>1}},
                native_config=>sub { Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1($_[1],$_[2]) },
                score_batch=>sub {
                    my ($config,$request) = @_;
                    my $host_payload = {%$request, request_version=>'guidance_host_request_v1', policy=>$policy, anchors=>[],
                        provider=>{provider_id=>$config->{id},program=>$config->{program},argv=>[],options=>$config->{options},artifacts=>$config->{artifacts},resources=>$config->{resources}}};
                    my $response = HTTP::Tiny->new(timeout=>5)->post($ENV{BLISS_TEST_MIXER_URL}, {headers=>{'content-type'=>'application/json'},content=>encode_json($host_payload)});
                    $score_result = eval { decode_json($response->{content}) };
                    return $score_result;
                },
            });
        my @contributions = map { $_->{aggregate_guidance}{artist_playcount}{contribution} }
            grep { ref($_->{aggregate_guidance}{artist_playcount}) eq 'HASH' } values %{$profile->{by_url} || {}};
        ok(ref($score_result) eq 'HASH' && $score_result->{valid}, 'Lab adapter receives a successful real indexed mixer response');
        ok(grep(defined($_) && $_ != 0, @contributions), 'real exact-credit artist play-count guidance contributes to Lab selection weights');
        diag('Lab profile artist contributions: ' . scalar(@contributions));
    }
}
$exchange->({type=>'close',spi_version=>3});
close $input; close $output; close $error; waitpid($pid, 0);
my ($baseline_in, $baseline_out); my $baseline_err = gensym;
my $baseline_pid = open3($baseline_in, $baseline_out, $baseline_err, $ENV{BLISS_EXACT_CREDIT_NATIVE});
$baseline_in->autoflush(1);
my $baseline_exchange = sub { my ($request) = @_; print {$baseline_in} encode_json(v3_request($request)), "\n"; my $line = <$baseline_out>; return decode_json($line) };
$baseline_exchange->({type=>'describe',spi_version=>3});
my $baseline_prepared = $baseline_exchange->({type=>'prepare',spi_version=>3,job_id=>'baseline',options=>$options,artifacts=>[$artifacts[0],$artifacts[1]],resources=>\@resources,anchors=>[]});
is($baseline_prepared->{type}, 'prepared', 'non-indexed reference prepares from the same frozen inputs') or diag(encode_json($baseline_prepared));
my $baseline_scores = $baseline_exchange->({type=>'score',spi_version=>3,request_id=>'baseline',context=>{scope=>'global',left_anchor_id=>undef,right_anchor_id=>undef,context_track_ids=>[]},candidates=>[map {{candidate_id=>$_,lms_urlmd5=>$_}} @urls]});
is_deeply($scored->{signals}, $baseline_scores->{signals}, 'indexed candidate signals match the non-indexed reference');
$baseline_exchange->({type=>'close',spi_version=>3});
close $baseline_in; close $baseline_out; close $baseline_err; waitpid($baseline_pid, 0);
if (!$real) {
    my $writer = DBI->connect('dbi:SQLite:dbname=' . $paths{bliss}, '', '', { RaiseError => 1, PrintError => 0 });
    $writer->do(q{UPDATE TracksV2 SET Artist='Changed' WHERE File='url-003000'});
    $writer->disconnect;
    ok(!$state->{is_current}->(), 'a real source update invalidates the finished index');
}
my @owned_artifacts = ($state->{artifact}{path}, map { $state->{sources}{$_}{path} } qw(identities bliss catalogue));
$manager->shutdown;
ok(!grep(!-e $_, @owned_artifacts), 'the active scoring lease retains all index artifacts during shutdown');
undef $state;
ok(!grep(-e $_, @owned_artifacts), 'completed artifacts are removed after their last lease is released');
done_testing();

package ExactCreditRealTrack;
sub url { $_[0]{url} }
sub urlmd5 { $_[0]{url} }
