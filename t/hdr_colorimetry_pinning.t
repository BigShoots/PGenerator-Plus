#!/usr/bin/perl
# HDR10, HLG and Dolby Vision are BT.2100 signals: the AVI infoframe must
# say BT.2020 whatever gamut is being measured inside them. Before this,
# a GCI gamut command (PRIM/CLSP BT709, CONF_HDR with BT.709 primaries), the
# GCI coherence pass, a classic client or a WebUI POST could leave
# colorimetry 2 in the conf while HDR was on, and drm_override.so puts the
# conf value on the wire. The reverse also held: leaving HDR/DV for SDR
# without naming a colorimetry kept the BT.2020 flag (and the BT.2020 YCbCr
# matrix) in SDR.
use strict;
use warnings;
no warnings qw(redefine once);
use FindBin qw($Bin);
use Test::More;

my $dir="$Bin/../usr/share/PGenerator";
sub slurp { local $/; open(my $fh,'<',$_[0]) or die "$_[0]: $!"; my $s=<$fh>; close $fh; $s }

# --- command.pm: every renderer start pins HDR10/HLG to BT.2020 ---
do "$dir/command.pm";
plan skip_all => "command.pm subs not loadable" unless defined &main::normalize_signal_mode_conf;
require "$dir/webui.pm";
my @sudo;
local *main::sudo=sub { push @sudo,[@_]; "OK" };
local *main::log=sub { 1 };
our %pgenerator_conf;
my $normalize=sub {
 %main::pgenerator_conf=@_;
 @sudo=();
 main::normalize_signal_mode_conf();
 return $main::pgenerator_conf{"colorimetry"};
};
is($normalize->(is_hdr=>"1",eotf=>"2",colorimetry=>"2",signal_mode=>"hdr10"),"9",'HDR10 with colorimetry 2 is started as 9');
ok((grep { $_->[1] eq "colorimetry" && $_->[2] eq "9" } @sudo),'and the conf file is written');
is($normalize->(is_hdr=>"1",eotf=>"3",colorimetry=>"2",signal_mode=>"hlg"),"9",'HLG with colorimetry 2 is started as 9');
is($normalize->(is_hdr=>"1",eotf=>"2",colorimetry=>"",signal_mode=>"hdr10"),"9",'HDR10 with no colorimetry is started as 9');
is($normalize->(is_hdr=>"1",eotf=>"2",colorimetry=>"10",signal_mode=>"hdr10"),"10",'HDR10 keeps 10 (BT.2020 YCC)');
is($normalize->(is_hdr=>"0",eotf=>"0",colorimetry=>"9",signal_mode=>"sdr"),"9",'SDR BT.2020 is left alone');
is($normalize->(is_hdr=>"0",eotf=>"0",colorimetry=>"2",signal_mode=>"sdr"),"2",'SDR BT.709 is left alone');

{
 my $src=slurp("$dir/command.pm");
 my ($apply)=$src=~/(sub apply_drm_properties \(\@\) \{.*?\n\})/s;
 like($apply,qr/\$colorimetry=&hdr_colorimetry\(\$colorimetry\) if\(int\(\$pgenerator_conf\{"is_hdr"\} \|\| 0\) == 1\);/,
      'apply_drm_properties writes BT.2020 colorimetry while HDR is on');
}

# --- daemon.pm: GCI paths cannot flag an HDR signal BT.709 ---
{
 my $src=slurp("$dir/daemon.pm");
 like($src,qr/my \$want_colorimetry=\(\$eotf_val >= 2\) \? "9" : "2";/,
      'coherence pass: HDR/HLG colorimetry is 9 regardless of primaries');
 unlike($src,qr/want_colorimetry=.*prim_val/,'coherence pass no longer keys colorimetry on primaries');
 my ($save)=$src=~/(my \$calman_save_setting = sub \{.*?\n\t     \};)/s;
 ok(defined $save,'conf save helper found');
 like($save,qr/\$conf_val="9" if\(\$conf_key eq "colorimetry" && int\(\$pgenerator_conf\{"is_hdr"\} \|\| 0\) == 1\);.*?&sudo\("SET_PGENERATOR_CONF"/s,
      'save helper pins colorimetry to 9 while is_hdr=1, before writing');
 # Leaving HDR must write is_hdr=0 before the SDR colorimetry, or the pin
 # above would keep 9 in SDR.
 my ($nondv)=$src=~/(my \$calman_set_non_dv_mode = sub \{.*?\n    \};)/s;
 ok(defined $nondv && index($nondv,'$calman_save_setting->("is_hdr"') < index($nondv,'$calman_save_setting->("colorimetry"'),
    'non-DV mode switch saves is_hdr before colorimetry');
}

# --- webui.pm: /api/config ---
local *main::webui_reload_pgenerator_conf=sub {1};
local *main::sync_pattern_bits_default=sub {1};
local *main::webui_renderer_restart_begin=sub {'restart-1'};
local *main::resolve_redraw_last=sub {1};
local *main::pg_dv_transport_mode=sub {$_[0]||'standard'};
local *main::pg_dv_transport_color_format=sub {'0'};
local *main::pg_dv_transport_interface=sub {'0'};
local *main::pg_dv_transport_ll_flag=sub {'0'};
local *main::pg_dv_transport_max_bpc=sub {'8'};
local *main::pg_dv_transport_std_flag=sub {'1'};
my $post=sub { @sudo=(); main::webui_apply_config(shift); return $main::pgenerator_conf{"colorimetry"}; };

%main::pgenerator_conf=(signal_mode=>"sdr",is_hdr=>"0",is_sdr=>"1",eotf=>"0",colorimetry=>"2",color_format=>"0",max_bpc=>"8",rgb_quant_range=>"2");
is($post->('{"signal_mode":"hdr10","colorimetry":"2"}'),"9",'POST HDR10 with colorimetry 2 is stored as 9');
is($main::pgenerator_conf{"sdr_colorimetry"},"2",'the SDR colorimetry is remembered on leaving SDR');
is($post->('{"signal_mode":"hdr10","colorimetry":"2"}'),"9",'POST colorimetry 2 while in HDR10 stays 9');
is($post->('{"signal_mode":"sdr"}'),"2",'POST SDR without colorimetry restores the SDR value');

%main::pgenerator_conf=(signal_mode=>"sdr",is_hdr=>"0",is_sdr=>"1",eotf=>"0",colorimetry=>"9",color_format=>"0",max_bpc=>"8",rgb_quant_range=>"2");
is($post->('{"signal_mode":"hlg"}'),"9",'POST HLG from SDR BT.2020 is 9');
is($main::pgenerator_conf{"sdr_colorimetry"},"9",'SDR BT.2020 is what gets remembered');
is($post->('{"signal_mode":"sdr"}'),"9",'and comes back on return to SDR');

%main::pgenerator_conf=(signal_mode=>"dv",is_hdr=>"1",is_sdr=>"0",eotf=>"2",dv_status=>"1",is_std_dovi=>"1",colorimetry=>"9",color_format=>"0",max_bpc=>"8",rgb_quant_range=>"2");
is($post->('{"signal_mode":"sdr"}'),"2",'DV -> SDR with nothing remembered goes back to BT.709');

%main::pgenerator_conf=(signal_mode=>"hdr10",is_hdr=>"1",is_sdr=>"0",eotf=>"2",colorimetry=>"9",sdr_colorimetry=>"2",color_format=>"0",max_bpc=>"10",rgb_quant_range=>"2");
is($post->('{"signal_mode":"sdr","colorimetry":"9"}'),"9",'HDR -> SDR naming BT.2020 keeps the posted value');

%main::pgenerator_conf=(signal_mode=>"sdr",is_hdr=>"0",is_sdr=>"1",eotf=>"0",colorimetry=>"2",color_format=>"0",max_bpc=>"8",rgb_quant_range=>"2");
is($post->('{"signal_mode":"sdr","max_luma":"1000"}'),"2",'an SDR -> SDR POST leaves colorimetry alone');
ok(!(grep { $_->[1] eq "colorimetry" || $_->[1] eq "sdr_colorimetry" } @sudo),'and writes neither colorimetry key');

done_testing();
