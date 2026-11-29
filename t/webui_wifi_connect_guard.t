#!/usr/bin/perl
# oldman #100: webui_wifi_connect() validated looser than
# webui_wifi_ap_apply(): no passphrase byte bound, no leading-dash check on
# the passphrase, and a character-count SSID cap. Connect now uses the
# same predicate as apply (bytes::length ssid <= 32 and psk <= 63, no
# control bytes, no leading dash on either) and keeps its error message.
# Model: t/webui_wifi_ap_config.t (apply leg).
use strict;
use warnings;
no warnings qw(redefine once);
use FindBin qw($Bin);
use Test::More;
use JSON::PP qw(decode_json);
binmode(Test::More->builder->output,':utf8');
binmode(Test::More->builder->failure_output,':utf8');
require "$Bin/../usr/share/PGenerator/webui.pm";

my @sudo;
local *main::sudo = sub { @sudo = @_; "OK\nip_address=10.0.0.9" };
# wide-char shape: Perl character strings JSON-encoded to UTF-8, the way the
# browser's JSON.stringify body arrives
sub connect_body { return JSON::PP->new->utf8(1)->encode({ssid=>$_[0], psk=>$_[1]}); }
# raw-byte shape: the body spelled directly as UTF-8 bytes
sub raw_body { return '{"ssid":"'.$_[0].'","psk":"'.$_[1].'"}'; }
sub try_connect { return decode_json(main::webui_wifi_connect($_[0])); }
my $u="\x{e9}";              # 1 char, 2 UTF-8 bytes
my $ub="\xc3\xa9";           # the same character as raw bytes

# --- accepted at the byte boundaries; values reach sudo intact ---
for my $case (
 [connect_body('y' x 30 . $u, 'abcdefgh'),           'y' x 30 . $ub, 'abcdefgh', 'wide-char SSID of exactly 32 bytes'],
 [raw_body($ub x 16, 'abcdefgh'),                    $ub x 16,       'abcdefgh', 'raw-byte SSID of exactly 32 bytes (16 chars)'],
 [connect_body('net', 'a' x 61 . $u),                'net',          'a' x 61 . $ub, 'wide-char passphrase of exactly 63 bytes'],
 [raw_body('net', 'a' x 61 . $ub),                   'net',          'a' x 61 . $ub, 'raw-byte passphrase of exactly 63 bytes'],
 [connect_body('net', 'a' x 63),                     'net',          'a' x 63,  'ASCII passphrase of 63 bytes'],
 [connect_body('net', 'pass-word'),                  'net',          'pass-word', 'dash inside the passphrase is fine'],
 [connect_body('my-net', 'abcdefgh'),                'my-net',       'abcdefgh', 'dash inside the SSID is fine'],
 [connect_body('open', ''),                          'open',         '',        'empty psk still connects (open network)'],
) {
 my ($body,$want_ssid,$want_psk,$label)=@$case;
 @sudo=();
 my $res=try_connect($body);
 is($res->{status}, 'ok', "accepted: $label") or diag(JSON::PP->new->encode($res));
 is($sudo[2], $want_ssid, "... SSID reaches WIFI_APPLYCONF unchanged");
 is($sudo[3], $want_psk, "... psk reaches WIFI_APPLYCONF unchanged");
}

# --- rejected: bounds, control bytes, leading dash ---
@sudo=();
for my $case (
 [connect_body('y' x 31 . $u, 'abcdefgh'),     'wide-char SSID of 33 bytes (32 chars)'],
 [connect_body($u x 32, 'abcdefgh'),           'wide-char SSID of 32 chars / 64 bytes'],
 [raw_body($ub x 16 . 'y', 'abcdefgh'),        'raw-byte SSID of 33 bytes (17 chars)'],
 [connect_body('x' x 33, ''),                  'ASCII SSID of 33 bytes'],
 [connect_body('net', 'a' x 62 . $u),          'wide-char passphrase of 64 bytes (63 chars)'],
 [raw_body('net', 'a' x 62 . $ub),             'raw-byte passphrase of 64 bytes (63 chars)'],
 [connect_body('net', 'a' x 64),               'ASCII passphrase of 64 bytes'],
 [connect_body("a\x01b", 'abcdefgh'),          'SSID with \\x01'],
 [connect_body("a\nb", 'abcdefgh'),            'SSID with \\n'],
 [connect_body("a\rb", 'abcdefgh'),            'SSID with \\r'],
 [connect_body("a\x00b", 'abcdefgh'),          'SSID with \\x00'],
 [connect_body("a\x7fb", 'abcdefgh'),          'SSID with \\x7f'],
 [connect_body('net', "pass\x01word"),         'psk with \\x01'],
 [connect_body('net', "pass\nword"),           'psk with \\n'],
 [connect_body('net', "pass\rword"),           'psk with \\r'],
 [connect_body('net', "pass\x7fword"),         'psk with \\x7f'],
 [connect_body('-p', 'abcdefgh'),              'dash-led SSID'],
 [connect_body('net', '-pssphrase'),           'dash-led psk'],
 [connect_body('net', '--help'),               'double-dash-led psk'],
) {
 my ($body,$label)=@$case;
 my $res=try_connect($body);
 is($res->{status}, 'error', "rejected: $label");
 is($res->{message}, 'Invalid SSID or password', "... keeps the existing message: $label");
}
is(scalar(@sudo), 0, 'rejected requests never reach sudo');

done_testing();
