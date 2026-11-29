#!/usr/bin/perl
# Low Latency Dolby Vision (LLDV): source-led PQ YCbCr 4:2:2 on a 12 bpc link,
# limited range, the LL bit in the Dolby VSIF. It was retired while its 12 bpc
# config made the Pi 4 renderer ask for a 16F EGL surface (no such config in
# Mesa: "No EGL configs with appropriate attributes"). The renderer now draws
# LLDV into the 10-bit surface and the HDMI output carries 12 bpc.
#
# Pinned here: the transport helpers, the renderer and drm_override choices
# (10-bit surface, kernel dv_interface 2), the WebUI surfaces, and that LLDV
# patterns are HDR10's 10-bit PQ codes rather than the standard-DV tunnel's.
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";
my $root = "$Bin/..";

# variables.pm's top-level runtime touches threads::shared (which dies in a
# unit test), but every sub compiles first; do() traps the die.
unshift @INC, $dir;
do "$dir/variables.pm";
ok(defined &main::pg_dv_transport_mode, 'pg_dv_transport_mode is defined');

our %pgenerator_conf;

# --- transport helpers ---
%pgenerator_conf = ();
is(main::pg_dv_transport_mode('lldv'),     'lldv',     'lldv is a transport again');
is(main::pg_dv_transport_mode('LLDV'),     'lldv',     'case-insensitive');
is(main::pg_dv_transport_mode('standard'), 'standard', 'standard stays standard');
is(main::pg_dv_transport_mode(),           'standard', 'no candidate and no conf: standard');
is(main::pg_dv_transport_mode('', 'junk', 'lldv'), 'lldv', 'skips empty and unknown candidates');
is(main::pg_dv_transport_mode('standard', 'lldv'), 'standard', 'the first named transport wins');
%pgenerator_conf = (dv_transport => 'lldv');
is(main::pg_dv_transport_mode(),           'lldv',     'falls back to the persisted transport');
is(main::pg_dv_transport_mode('standard'), 'standard', 'an explicit request beats the conf');
%pgenerator_conf = ();

is(main::pg_dv_transport_color_format('lldv'), '2',  'LLDV is YCbCr 4:2:2');
is(main::pg_dv_transport_max_bpc('lldv'),      '12', 'LLDV runs a 12 bpc link');
is(main::pg_dv_transport_ll_flag('lldv'),      '1',  'LLDV sets the low-latency flag');
is(main::pg_dv_transport_std_flag('lldv'),     '0',  'LLDV is not standard DV');
is(main::pg_dv_transport_interface('lldv'),    '1',  'LLDV sets the DV interface');
is(main::pg_dv_transport_quant_range('lldv'),  '1',  'LLDV is signalled as limited range');
is(main::pg_dv_transport_quant_range('standard'), '2', 'standard DV keeps full-range RGB');
is(main::pg_dv_transport_color_format('standard'), '0', 'standard DV stays RGB');
isnt(main::pg_dv_transport_max_bpc('standard'), '12', 'standard DV never asks for 12 bpc');
is(main::pg_dv_transport_max_bpc('standard', '10'), '10', 'standard DV keeps a 10 bpc request');

# --- renderer, drm_override and the WebUI surfaces ---
my $slurp = sub { local $/; open(my $fh, '<', $_[0]) or die "$_[0]: $!"; my $c = <$fh>; close $fh; $c };
my $win   = $slurp->("$root/src/ofxRPI4Window/src/ofxRPI4Window.cpp");
my $ovr   = $slurp->("$root/usr/lib/drm_override.c");
my $webui = $slurp->("$dir/webui.pm");
my $body  = $slurp->("$dir/webui-body.html");
my $appjs = $slurp->("$dir/webui-app.js");
my $conf  = $slurp->("$dir/conf.pm");
my $pat   = $slurp->("$dir/pattern.pm");

unlike($win, qr/Low Latency DoVi\(12 bit\)[^\n]*\n\s*\n?\s*FindModifiers\(DRM_FORMAT_ABGR16161616F/,
  'the 12 bpc LLDV branch no longer asks for the 16F surface');
my @ll12 = ($win =~ /Low Latency DoVi\(12 bpc output, 10 bit surface\)[^\n]*\n(?:[^\n]*\n){0,2}?\s*FindModifiers\(DRM_FORMAT_ABGR2101010/g);
is(scalar(@ll12), 2, 'setup() and update() both render 12 bpc LLDV into the 10-bit surface');
like($win, qr/dovi\.dv_interface = ofxRPI4Window::is_std_DoVi \? 0 : \(dv_interface \? 2 : 0\);/,
  'the renderer hands the kernel dv_interface 2 for LLDV');
like($ovr, qr/return is_dovi_ll_transport\(\) \? 0x02 : 0x01;/, 'drm_override hands the kernel 2 for LLDV');

like($webui, qr/\$dv_transport_modes='"standard","lldv"'/, 'capabilities offer both transports');
like($body,  qr/<option value="lldv">/,                   'the Transport select offers LLDV');
like($appjs, qr/return String\(value\|\|''\)\.toLowerCase\(\)==='lldv' \? 'lldv' : 'standard';/,
  'dvTransportMode() keeps lldv');
like($appjs, qr/dv_transport:'lldv'[^}]*color_format:'2',max_bpc:'12',rgb_quant_range:'1'/,
  'the WebUI LLDV defaults are 4:2:2, 12 bpc, limited');
unlike($appjs, qr/const modes=\['standard'\]/, 'the DV transport list no longer shadows the resolution list');

# --- LLDV patterns are HDR10's 10-bit PQ codes ---
like($webui, qr/return "hdr10" if\(\$signal_mode eq "dv" && &webui_lldv_transport_active\(\)\);/,
  'server: LLDV pattern signal mode is hdr10');
like($webui, qr/return 10 if\(\$signal_mode eq "dv" && &webui_lldv_transport_active\(\)\);/,
  'server: LLDV patterns are 10-bit');
like($appjs, qr/if\(mode==='dv'&&meterLldvTransportActive\(\)\) return 'hdr10';/,
  'page: LLDV charts and series use HDR10 targets');
like($conf, qr/is_ll_dovi[^\n]*\n[^\n]*\$bits_default=10;/, 'conf.pm: LLDV pattern default is 10-bit');
like($pat,  qr/\$dv=0 if\(int\(\$pgenerator_conf\{"is_ll_dovi"\}/, 'pattern.pm: the LLDV idle seed is not the tunnel');
like($webui, qr/Leaving low-latency DV:.*?\$changes\{"max_bpc"\}="10" if\("\$bpc" eq "12"\);/s,
  'leaving LLDV drops its 12 bpc to 10');

done_testing();
