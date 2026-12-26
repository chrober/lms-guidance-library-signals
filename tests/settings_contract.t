use strict;
use warnings;
use Test::More;
use lib '.';

{
    package TestPrefs;
    sub new { bless { values => {} }, shift }
    sub init {
        my ($self, $defaults) = @_;
        $self->{values}->{$_} = $defaults->{$_}
            for grep { !exists $self->{values}->{$_} } keys %{$defaults};
    }
    sub get { $_[0]->{values}->{$_[1]} }
    sub set { $_[0]->{values}->{$_[1]} = $_[2] }

    package Slim::Utils::Prefs;
    my %prefs;
    sub preferences { $prefs{$_[0]} ||= TestPrefs->new }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;

    package Slim::Web::Settings;
    sub import { }
    sub new { bless {}, shift }
    sub handler {
        my ($class, $client, $params) = @_;
        if ($params->{saveSettings}) {
            my ($prefs, @keys) = $class->prefs($client);
            $prefs->set($_, $params->{'pref_' . $_}) for @keys;
        }
        return 1;
    }
    $INC{'Slim/Web/Settings.pm'} = __FILE__;

    package Slim::Utils::PluginManager;
    our @ENABLED = ('Plugins::AlternativePlayCount::Plugin');
    sub enabledPlugins { return @ENABLED }
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;

    package Slim::Utils::Strings;
    sub string { return $_[0] }
    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
}

require 'LibrarySignals/Provider.pm';
$INC{'Plugins/LibrarySignals/Provider.pm'} = $INC{'LibrarySignals/Provider.pm'};
require 'LibrarySignals/Settings.pm';

is(Plugins::LibrarySignals::Settings->name, 'PLUGIN_LIBRARYSIGNALS_NAME',
    'provider has its own settings-page title');
is(Plugins::LibrarySignals::Settings->page,
    'plugins/LibrarySignals/settings/librarysignals.html',
    'provider owns a separate settings template');
ok(Plugins::LibrarySignals::Settings->prefs,
    'settings page owns a provider preference namespace');

my $descriptor = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
my %render_as = map { $_->{key} => $_->{render_as} } @{$descriptor->{controls}};
my %control_type = map { $_->{key} => $_->{type} } @{$descriptor->{controls}};
is($control_type{use_alternative_play_count}, 'boolean',
    'APC source is published to host settings as a checkbox');
is($render_as{playcount_influence}, 'slider',
    'play-count influence declares the slider UI used on the provider page');
is($render_as{last_played_horizon_days}, 'number',
    'last-played horizon declares the plain numeric UI used on the provider page');
is($render_as{library_age_horizon_days}, 'number',
    'library-age horizon declares the plain numeric UI used on the provider page');

{
    no warnings qw(redefine once);
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        return {available=>1, alternative_play_count_available=>1};
    };
    my $params = {prefs=>{}};
    Plugins::LibrarySignals::Settings->beforeRender($params);
    my $groups = $params->{provider_settings_groups};
    is_deeply([map { $_->{label_token} } @{ref($groups) eq 'ARRAY' ? $groups : []}], [
        'GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED', 'GUIDANCE_LIBRARY_SIGNALS_GROUP_TRACKS',
        'GUIDANCE_LIBRARY_SIGNALS_GROUP_ALBUMS', 'GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS',
    ], 'provider page derives its ordered groups from the descriptor');
    my @rendered = map { @{$_->{controls}} } @{ref($groups) eq 'ARRAY' ? $groups : []};
    is_deeply([map { $_->{key} } @rendered], [map { $_->{key} } @{$descriptor->{controls}}],
        'provider page derives its control order and availability from the descriptor');
    my ($slider) = grep { $_->{key} eq 'playcount_influence' } @rendered;
    is($slider->{render_as}, 'slider', 'provider page gets the slider style from the descriptor');
    is($slider->{effective_value}, 0, 'provider page preserves an explicit zero value');
    my $custom = Plugins::LibrarySignals::Settings::_settings_groups({controls=>[
        {key=>'novel', type=>'integer', group_label_token=>'OTHER',
            group_description_token=>'OTHER_DESC', factory_default=>3, render_as=>'number'},
    ]}, {novel=>7}, {});
    is($custom->[0]{controls}[0]{effective_value}, 7,
        'a newly declared control appears with its provider value without a template edit');
    is($custom->[0]{description_token}, 'OTHER_DESC',
        'a newly declared group supplies its own description');
}

open my $template, '<', 'LibrarySignals/HTML/EN/plugins/LibrarySignals/settings/librarysignals.html'
    or die "Cannot read settings template: $!";
my $template_source = do { local $/; <$template> };
like($template_source, qr/\[% PROCESS settings\/footer\.html %\]/,
    'settings template includes the standard footer with its Save button');
like($template_source, qr/FOREACH group IN provider_settings_groups/,
    'settings page renders descriptor-derived groups');
like($template_source, qr/FOREACH control IN group\.controls/,
    'settings page renders controls from each descriptor-derived group');
like($template_source, qr/alternative_play_count_fallback/,
    'settings page reports when a saved APC preference falls back to native Lyrion data');
like($template_source, qr/control\.enum_options/, 'settings page renders descriptor-defined enum options');
my @groups = map { $_->{group_label_token} || '' } @{$descriptor->{controls}};
is_deeply([grep { length } @groups], [
    ('GUIDANCE_LIBRARY_SIGNALS_GROUP_SHARED') x 2,
    ('GUIDANCE_LIBRARY_SIGNALS_GROUP_TRACKS') x 4,
    ('GUIDANCE_LIBRARY_SIGNALS_GROUP_ALBUMS') x 2,
    ('GUIDANCE_LIBRARY_SIGNALS_GROUP_ARTISTS') x 3,
], 'provider controls declare ordered shared, track, album and artist groups');
for my $group (qw(SHARED TRACKS ALBUMS ARTISTS)) {
    my @controls = grep { ($_->{group_label_token} || '') eq "GUIDANCE_LIBRARY_SIGNALS_GROUP_$group" } @{$descriptor->{controls}};
    ok(@controls && !grep(($_->{group_description_token} || '') ne "GUIDANCE_LIBRARY_SIGNALS_GROUP_${group}_DESC", @controls),
        "$group controls provide the same description to host pages");
}
open my $strings, '<:encoding(UTF-8)', 'LibrarySignals/strings.txt' or die $!;
my $translations = do { local $/; <$strings> };
like($translations, qr/GUIDANCE_LIBRARY_SIGNALS_PLAYCOUNT_INFLUENCE\s+EN\s+Track play-count influence\s+DE\s+Einfluss der Titelwiedergaben/, 'play-count label identifies tracks in both languages');
like($translations, qr/GUIDANCE_LIBRARY_SIGNALS_LAST_PLAYED_INFLUENCE\s+EN\s+Track last-played influence\s+DE\s+Einfluss der letzten Titelwiedergabe/, 'last-played label identifies tracks in both languages');
for my $key (qw(album_playcount_influence artist_playcount_influence album_last_played_influence artist_last_played_influence)) {
    is($render_as{$key}, 'slider', "$key uses the same slider style in hosts");
}
unlike($template_source, qr/<h3>\s*\[%\s*"PLUGIN_LIBRARYSIGNALS_STATUS"/,
    'settings page does not show a provider status section');
my $prefs = Slim::Utils::Prefs::preferences('plugin.guidancelibrarysignals');
$prefs->set('artist_identity_mode', 'follow_lab');
@Slim::Utils::PluginManager::ENABLED = ();
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1 });
is($prefs->get('artist_identity_mode'), 'follow_lab', 'hidden follow Lab preference survives saving while Lab is unavailable');
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1, pref_artist_identity_mode => 'shared_artist' });
is($prefs->get('artist_identity_mode'), 'follow_lab', 'displayed fallback does not overwrite a hidden follow preference');
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1, pref_artist_identity_mode => 'shared_artist', artist_identity_changed => 1 });
is($prefs->get('artist_identity_mode'), 'shared_artist', 'an explicit selection of the displayed fallback replaces the hidden follow preference');
$prefs->set('artist_identity_mode', 'follow_lab');
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1, pref_artist_identity_mode => 'primary_artist' });
is($prefs->get('artist_identity_mode'), 'primary_artist', 'artist identity can be explicitly overridden');
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1, pref_album_playcount_influence => -60 });
is($prefs->get('album_playcount_influence'), -60, 'saving persists the aggregate influence');
$prefs->set('use_alternative_play_count', 1);
@Slim::Utils::PluginManager::ENABLED = ();
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1 });
is($prefs->get('use_alternative_play_count'), 1,
    'saving while APC is unavailable preserves its hidden provider setting');
@Slim::Utils::PluginManager::ENABLED = ('Plugins::AlternativePlayCount::Plugin');
Plugins::LibrarySignals::Settings->handler(undef, { saveSettings => 1 });
is($prefs->get('use_alternative_play_count'), 0,
    'when APC is available, saving an unchecked control disables the setting');

{
    no warnings qw(redefine once);
    my $base = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
    my @controls = (@{$base->{controls}}, {key=>'novel', type=>'integer',
        minimum=>0, maximum=>10, factory_default=>3});
    local *Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1 = sub {
        return {%$base, controls=>\@controls};
    };
    $prefs->set('novel', 3);
    $prefs->set('playcount_influence', -40);
    Plugins::LibrarySignals::Settings->handler(undef, {pref_novel=>7});
    is($prefs->get('novel'), 3, 'viewing a page with a form value does not save it');
    Plugins::LibrarySignals::Settings->handler(undef, {saveSettings=>1, pref_novel=>7});
    is($prefs->get('novel'), 7, 'a newly declared integer control saves without a separate key list');
    is($prefs->get('playcount_influence'), -40, 'omitted controls retain their existing values when saving');
    Plugins::LibrarySignals::Settings->handler(undef, {saveSettings=>1, pref_novel=>20});
    is($prefs->get('novel'), 10, 'a newly declared integer control uses descriptor validation');
}

done_testing;
