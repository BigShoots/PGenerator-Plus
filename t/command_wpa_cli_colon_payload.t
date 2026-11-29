#!/usr/bin/perl
# PR 67 review nit: the colon carrier feeding wpa_cli() (socket commands
# SET_WIFI_APPLY_CONF:ssid:psk and SET_WIFI_AP_APPLYCONF:ssid:pass in
# pgenerator_cmd) split the payload at the FIRST colon, so an SSID
# containing ":" reached WIFI_APPLYCONF / WIFI_AP_APPLYCONF truncated at
# the colon — the same "delimiter eats the value" class #66 fixed on the
# webui JSON leg. The carrier is ambiguous (one separator, two fields);
# the fix splits at the LAST colon so SSID integrity wins, and a
# colon-less payload yields an empty passphrase instead of undef (which
# encode_base64 in sudo() would warn on).
# Model: t/rgb_limited_unity_conf_writer.t (do-load command.pm, skip if
# its subs are not loadable here).
use strict;
use warnings;
no warnings qw(redefine once);
use FindBin qw($Bin);
use Test::More;

my $dir="$Bin/../usr/share/PGenerator";
do "$dir/command.pm";
plan skip_all => "command.pm subs not loadable" unless defined &main::wpa_cli;

my @sudo;
local *main::sudo = sub { @sudo = @_; "OK" };

# --- AP route: WIFI_AP_APPLYCONF (ssid, pass) ---
@sudo = ();
is(main::wpa_cli('WIFI_AP_APPLYCONF:My:Net:pass123'), "OK", 'AP carrier returns sudo response');
is_deeply([@sudo[0..2]], ['WIFI_AP_APPLYCONF','My:Net','pass123'],
  'SSID with a colon survives the carrier split');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:SSID:colon:word1');
is_deeply([@sudo[1..2]], ['SSID:colon','word1'],
  'documented tradeoff: a passphrase with a colon is unsupported on this carrier — the boundary lands on its last colon and the SSID tail becomes the pass');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:plain:pass123');
is_deeply([@sudo[0..2]], ['WIFI_AP_APPLYCONF','plain','pass123'],
  'colon-free carrier unchanged');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:caf'."\xc3\xa9".' x:pass123');
is($sudo[1], "caf\xc3\xa9 x", 'non-ASCII SSID bytes reach sudo unchanged');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:evil\\:"quote-pw1');
is_deeply([@sudo[1..2]], ['evil\\','"quote-pw1'],
  'backslash SSID and quote-led passphrase are not re-mangled');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:noColonOnly');
is_deeply([@sudo[0..2]], ['WIFI_AP_APPLYCONF','noColonOnly',''],
  'colon-less payload yields empty pass, never undef');

@sudo = ();
main::wpa_cli('WIFI_AP_APPLYCONF:');
is_deeply([@sudo[1..2]], ['',''], 'empty payload passes empty strings (root side rejects)');

# --- connect route: WIFI_APPLYCONF (interface, ssid, psk) ---
@sudo = ();
is(main::wpa_cli('WIFI_APPLYCONF:My:Net:pass123'), "OK", 'connect carrier returns sudo response');
is_deeply([@sudo[0..3]], ['WIFI_APPLYCONF','wlan0','My:Net','pass123'],
  'connect route: SSID with a colon survives, interface arg kept');

@sudo = ();
main::wpa_cli('WIFI_APPLYCONF:noColonOnly');
is_deeply([@sudo[0..3]], ['WIFI_APPLYCONF','wlan0','noColonOnly',''],
  'connect route: colon-less payload yields empty psk, never undef');

# --- oldman #98: control bytes fail fast at the carrier, both routes ---
for my $payload ("good\rctrl_interface_group=0:pass1234", "good:pass\r1234",
                 "nul\x00ssid:pass1234", "del\x7f:pass1234", "tab\tssid:pass1234",
                 "good\nlogger_syslog=-1:pass1234") {
  (my $label=$payload)=~s/([\x00-\x1f\x7f])/sprintf("\\x%02x",ord($1))/ge;
  for my $route ('WIFI_AP_APPLYCONF', 'WIFI_APPLYCONF') {
    @sudo = ();
    is(main::wpa_cli("$route:$payload"), 'ERR:SSID and password must not contain control characters',
      "$route refuses control bytes: $label");
    is(scalar(@sudo), 0, "... never reaches sudo: $route $label");
  }
}

# --- untouched single-arg routes still take the fast path ---
@sudo = ();
main::wpa_cli('WIFI_SCAN');
is_deeply(\@sudo, ['WIFI_SCAN','wlan0'], 'WIFI_SCAN route untouched');
@sudo = ();
main::wpa_cli('WIFI_AP_ENABLE');
is_deeply(\@sudo, ['WIFI_AP_ENABLE','wlan0'], 'WIFI_AP_ENABLE route untouched');

done_testing();
