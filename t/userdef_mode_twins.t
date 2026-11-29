#!/usr/bin/perl
# The image boots with video=HDMI-A-1:1920x1080M@60, which adds a user-defined
# 1080p60 mode with negative sync polarity next to the EDID's CEA 1080p60
# (+hsync/+vsync). Selecting it sends VIC 0 with a full-range AVI, and Dolby
# Vision sinks (LG C2) stay in SDR showing a green picture for LLDV and for
# standard DV. A user-defined mode with an identical EDID twin is therefore
# hidden from every mode list, a saved or requested index moves to the twin,
# and the GCI mode matchers never pick it. A user-defined mode WITHOUT a twin
# (a display that answered without EDID) must stay listed and selectable.
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";

# variables.pm's top-level runtime touches threads::shared (which dies in a
# unit test), but every sub compiles first; do() traps the die.
unshift @INC, $dir;
do "$dir/variables.pm";
ok(defined &main::pg_mode_userdef_twins, 'pg_mode_userdef_twins is defined');

sub read_file {
 open my $fh, '<', $_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}

# modetest -c from a Pi 400 on an LG OLED65C2 (trimmed).
my $c2 = <<'MT';
33	32	connected	HDMI-A-1       	1600x900		45	32
  modes:
	index name refresh (Hz) hdisp hss hse htot vdisp vss vse vtot
  #0 3840x2160 60.00 3840 4016 4104 4400 2160 2168 2178 2250 594000 flags: phsync, pvsync; type: preferred, driver
  #17 1920x1080 120.00 1920 2008 2052 2200 1080 1084 1089 1125 297000 flags: phsync, pvsync; type: driver
  #20 1920x1080 60.00 1920 2008 2052 2200 1080 1084 1089 1125 148500 flags: nhsync, nvsync; type: userdef, driver
  #21 1920x1080 60.00 1920 2008 2052 2200 1080 1084 1089 1125 148500 flags: phsync, pvsync; type: driver
  #22 1920x1080 59.94 1920 2008 2052 2200 1080 1084 1089 1125 148352 flags: phsync, pvsync; type: driver
  #23 1920x1080i 30.00 1920 2008 2052 2200 1080 1084 1094 1125 74250 flags: phsync, pvsync, interlace; type: driver
  #30 1920x1080 24.00 1920 2558 2602 2750 1080 1084 1089 1125 74250 flags: phsync, pvsync; type: driver
  props:
	1 EDID:
MT
is_deeply(main::pg_mode_userdef_twins($c2), {20 => 21},
 'the -h/-v userdef 1080p60 maps to CEA 1080p60 (#21) and nothing else');

# Twin listed BEFORE the userdef mode.
(my $reordered = $c2) =~ s/^(\s*#20 [^\n]*\n)(\s*#21 [^\n]*\n)/$2$1/m;
is_deeply(main::pg_mode_userdef_twins($reordered), {20 => 21}, 'list order does not matter');

# No EDID: the video= mode is the only mode and must stay usable.
my $no_edid = <<'MT';
33	32	connected	HDMI-A-1       	0x0		1	32
  modes:
  #0 1920x1080 60.00 1920 2008 2052 2200 1080 1084 1089 1125 148500 flags: nhsync, nvsync; type: userdef, driver
MT
is_deeply(main::pg_mode_userdef_twins($no_edid), {}, 'a userdef mode without an EDID twin is kept');

# Same raster but a different clock (59.94 vs 60) is not a twin.
(my $fractional = $no_edid) =~ s/148500 flags/148352 flags/;
$fractional .= "  #1 1920x1080 60.00 1920 2008 2052 2200 1080 1084 1089 1125 148500 flags: phsync, pvsync; type: driver\n";
is_deeply(main::pg_mode_userdef_twins($fractional), {}, 'a different pixel clock is not a twin');

# Interlace must match.
my $interlaced = <<'MT';
  #0 1920x1080i 30.00 1920 2008 2052 2200 1080 1084 1094 1125 74250 flags: nhsync, nvsync, interlace; type: userdef, driver
  #1 1920x1080i 30.00 1920 2008 2052 2200 1080 1084 1094 1125 74250 flags: phsync, pvsync, interlace; type: driver
  #2 1920x1080 30.00 1920 2008 2052 2200 1080 1084 1094 1125 74250 flags: phsync, pvsync; type: driver
MT
is_deeply(main::pg_mode_userdef_twins($interlaced), {0 => 1}, 'an interlaced userdef mode maps to the interlaced twin');
is_deeply(main::pg_mode_userdef_twins(undef), {}, 'no modetest output: no twins');

# --- call sites ---
my $webui = read_file("$dir/webui.pm");
my ($modes_json) = $webui =~ /(sub webui_modes_json \(\@\) \{.*?\n\}\n)/s;
ok($modes_json, 'webui_modes_json located');
like($modes_json, qr/my %seen=map \{ \$_ => 1 \} keys %\{&pg_mode_userdef_twins\(\$output\)\};/,
 '/api/modes hides userdef twins (pre-seeded as already seen, so both parse passes skip them)');
like($webui, qr/my \$mode_twin=&pg_mode_userdef_twins\(\$mt\)->\{\$mode_idx\};\s*if\(defined \$mode_twin\) \{\s*\$mode_idx=\$mode_twin;\s*\$changes\{"mode_idx"\}="\$mode_idx";/,
 'a WebUI config save of a userdef twin stores the EDID mode');

my $command = read_file("$dir/command.pm");
like($command, qr/my \$set_twin=&pg_mode_userdef_twins\(scalar\(`timeout 3 \$modetest 2>\/dev\/null`\)\)->\{\$set_idx\};\s*\$set_idx=\$set_twin if\(defined \$set_twin\);\s*\}\s*&sudo\("SET_PGENERATOR_CONF","mode_idx",\$set_idx\);/,
 'SET_MODE of a userdef twin stores the EDID mode');
my ($hdmi_info) = $command =~ /(sub get_hdmi_info\(\) \{.*?\n\}\n)/s;
ok($hdmi_info, 'get_hdmi_info located');
like($hdmi_info, qr/defined \$mode_twins->\{\$conf_mode_idx\}\) \{\s*\$conf_mode_idx=\$mode_twins->\{\$conf_mode_idx\};\s*&sudo\("SET_PGENERATOR_CONF","mode_idx","\$conf_mode_idx"\);/,
 'a saved mode_idx pointing at a userdef twin is migrated to the EDID mode');
like($hdmi_info, qr/next\s+if\(exists \$mode_twins->\{\$1\}\);\s*my \@res_field/,
 'GET_MODES_AVAILABLE does not list userdef twins');
like($hdmi_info, qr/\$preferred_mode=\$twin_mode\s+if\(\$twin_mode ne "" && \$preferred_mode eq ""\);/,
 'the no-preferred fallback lands on the twin, not the hidden userdef mode');

my $daemon = read_file("$dir/daemon.pm");
my @skips = $daemon =~ /my \$mt_twins=&pg_mode_userdef_twins\(join\("",\@mt_lines\)\);/g;
is(scalar(@skips), 2, 'both GCI mode matchers compute the twins');
my @nexts = $daemon =~ /next if\(exists \$mt_twins->\{\$m_idx\}\);/g;
is(scalar(@nexts), 2, 'both GCI mode matchers skip userdef twins');

done_testing();
