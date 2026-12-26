use strict;
use warnings;
use Test::More;

BEGIN {
    eval { require Template; 1 } or plan skip_all => 'Template Toolkit is required for settings rendering';
    package LocalPrefs;
    sub get { return undef }
    package Slim::Utils::Prefs;
    sub preferences { bless {}, 'LocalPrefs' }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Web::Settings;
    sub handler { return 1 }
    $INC{'Slim/Web/Settings.pm'} = __FILE__;
}

use lib '.';
require 'LibrarySignals/Provider.pm';
$INC{'Plugins/LibrarySignals/Provider.pm'} = $INC{'LibrarySignals/Provider.pm'};
require 'LibrarySignals/Settings.pm';

my $groups = Plugins::LibrarySignals::Settings::_settings_groups({controls=>[
    {key=>'novel', type=>'integer', minimum=>-100, maximum=>100, factory_default=>0,
        render_as=>'slider', label_token=>'NOVEL_LABEL', help_token=>'NOVEL_HELP',
        group_label_token=>'GROUP_A', group_description_token=>'GROUP_A_DESC'},
    {key=>'horizon', type=>'integer', minimum=>30, maximum=>3650, factory_default=>365,
        render_as=>'number', label_token=>'HORIZON_LABEL', help_token=>'HORIZON_HELP',
        group_label_token=>'GROUP_A', group_description_token=>'GROUP_A_DESC'},
    {key=>'mode', type=>'enum', values=>[qw(a b)], option_labels=>{a=>'OPTION_A',b=>'OPTION_B'},
        factory_default=>'a', label_token=>'MODE_LABEL', help_token=>'MODE_HELP',
        group_label_token=>'GROUP_B', group_description_token=>'GROUP_B_DESC',
        unavailable_value_fallback_tokens=>{old=>'FALLBACK_NOTE'}},
]}, {novel=>-23, mode=>'b'}, {effective_default_fallbacks=>{mode=>'old'}});

open my $fh, '<', 'LibrarySignals/HTML/EN/plugins/LibrarySignals/settings/librarysignals.html'
    or die $!;
my $source = do { local $/; <$fh> };
$source =~ s/\[% PROCESS settings\/(?:header|footer)\.html %\]//g;
my $wrappers = <<'TT';
[% BLOCK settingSection %]<section>[% content %]</section>[% END %]
[% BLOCK setting %]<div class="setting">[% title %][% content %]</div>[% END %]
[% BLOCK settingGroup %]<div class="control">[% title %][% content %]</div>[% END %]
TT
my $template = Template->new({FILTERS=>{string=>sub { $_[0] }}})
    or die Template->error;
my $html = '';
ok($template->process(\($wrappers . $source), {
    provider_settings_groups=>$groups, provider_status=>{available=>1},
}, \$html), 'provider settings template renders') or diag $template->error;
like($html, qr/GROUP_A.*GROUP_A_DESC/s, 'descriptor group and description are rendered');
like($html, qr/sliderInput_-100_100_1[^"]*"\s+name="pref_novel"[^>]*value="-23"/s,
    'descriptor slider is rendered with its provider value');
like($html, qr/name="pref_novel"[^>]*size="5"/,
    'descriptor slider retains the established input width');
like($html, qr/class="stdedit"\s+name="pref_horizon"[^>]*size="6"/,
    'descriptor numeric field does not become a slider');
like($html, qr/<option value="b" selected="selected">OPTION_B<\/option>/,
    'descriptor enum option is localized and selected');
like($html, qr/name="mode_changed"/, 'enum retains its explicit-change marker');
like($html, qr/FALLBACK_NOTE/, 'fallback explanation is rendered');
done_testing;
