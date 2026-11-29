#!/usr/bin/perl
# YCbCr 4:2:2 must be requested with max bpc >= 10. vc4 only switches the
# link to 4:2:2 at 10 bpc or more; at 8 it silently falls back to RGB while
# the renderer keeps drawing 4:2:2 code values. A GCI client may set 4:2:2
# together with Bits 8, so neither the connector write in command.pm nor
# the renderer's own commits (through drm_override.so) may pass 8 through.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

my $dir="$Bin/../usr/share/PGenerator";
do "$dir/command.pm";
plan skip_all => "command.pm subs not loadable" unless defined &main::apply_drm_properties;
ok(defined &main::drm_max_bpc_for_output,'command.pm has drm_max_bpc_for_output');
# Without the helper the conf value went to the connector unchanged.
my $rule=defined &main::drm_max_bpc_for_output ? \&main::drm_max_bpc_for_output
 : sub { defined $_[0] ? $_[0] : "" };

# --- the Perl rule ---
is($rule->("8","2"),"10",'4:2:2 at 8 bpc requests 10');
is($rule->("","2"),"10",'4:2:2 without a conf max_bpc requests 10');
is($rule->(undef,"2"),"10",'4:2:2 with max_bpc missing requests 10');
is($rule->("10","2"),"10",'4:2:2 at 10 stays 10');
is($rule->("12","2"),"12",'4:2:2 at 12 stays 12');
is($rule->("8","0"),"8",'RGB at 8 stays 8');
is($rule->("8","1"),"8",'YCbCr 4:4:4 at 8 stays 8');
is($rule->("8",""),"8",'empty color_format (RGB) at 8 stays 8');
is($rule->("",'0'),"",'RGB without a conf max_bpc writes nothing');

# --- apply_drm_properties writes the derived value, not the raw conf ---
{
 local $/; open(my $fh,'<',"$dir/command.pm") or die $!; my $src=<$fh>; close $fh;
 my ($apply)=$src=~/(sub apply_drm_properties \(\@\) \{.*?\n\})/s;
 ok(defined $apply,'apply_drm_properties found');
 like($apply,qr/my \$max_bpc=&drm_max_bpc_for_output\(\$pgenerator_conf\{"max_bpc"\},\$color_fmt\);/,
      'max bpc request derived from conf max_bpc and color_format');
 like($apply,qr/my \$color_fmt=.*?my \$max_bpc=&drm_max_bpc_for_output/s,
      'color_format is read before the max bpc write');
}

# --- drm_override.so: the renderer's own commits get the same rule ---
require "$Bin/fixtures/drm_override_harness.pl";
my $exe=drm_override_harness_build(tempdir(CLEANUP=>1));
SKIP: {
 skip 'no host C compiler for the drm_override harness',5 unless $exe;
 my $bpc=sub { my @c=drm_override_harness_run($exe,shift,'single'); return $c[0] ? $c[0]{seen}{101} : undef; };
 is($bpc->("max_bpc=8
color_format=2
colorimetry=2
rgb_quant_range=1
dv_status=0
"),10,
    'shim: conf 4:2:2 + max_bpc=8 sends max bpc 10');
 is($bpc->("color_format=2
colorimetry=2
rgb_quant_range=1
dv_status=0
"),10,
    'shim: conf 4:2:2 without max_bpc sends max bpc 10');
 is($bpc->("max_bpc=12
color_format=2
colorimetry=9
rgb_quant_range=1
dv_status=1
"),12,
    'shim: conf 4:2:2 + max_bpc=12 keeps 12');
 is($bpc->("max_bpc=8
color_format=0
colorimetry=2
rgb_quant_range=1
dv_status=0
"),8,
    'shim: RGB + max_bpc=8 keeps 8');
 is($bpc->("max_bpc=8
color_format=1
colorimetry=2
rgb_quant_range=1
dv_status=0
"),8,
    'shim: YCbCr 4:4:4 + max_bpc=8 keeps 8');
}

done_testing();
