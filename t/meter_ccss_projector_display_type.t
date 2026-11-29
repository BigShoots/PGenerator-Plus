use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

# A CCSS whose DISPLAY_TYPE_REFRESH is missing must not make spotread run
# with -y p: the i1d3/Spyder drivers only define "p" for a projector CCSS
# installed into Argyll, and spotread exits with its usage text otherwise.
# The worker scripts and webui.pm's _resolve_ccss_yflag must agree.

my $bash=`sh -c 'command -v bash' 2>/dev/null`;chomp $bash;
plan skip_all=>'bash is not installed' if !$bash;

sub slurp { my ($p)=@_; open my $fh,'<',$p or die "$p: $!"; local $/; return <$fh>; }

# The CCSS display-type block of each worker: from the CCSS_REFRESH probe
# to the end of its if/elif/else chain.
my %blocks;
for my $script (qw(meter_session.sh meter_series.sh)) {
 my $src=slurp("$Bin/../usr/bin/$script");
 my ($block)=$src=~/(^[ \t]*CCSS_REFRESH=\$\(grep.*?^[ \t]*fi\n[ \t]*fi\n)/ms;
 ok($block,"$script: CCSS display-type block found");
 $blocks{$script}=$block||'';
}

# Load webui.pm's _resolve_ccss_yflag on its own.
my $pm=slurp("$Bin/../usr/share/PGenerator/webui.pm");
my ($resolver)=$pm=~/^(sub _resolve_ccss_yflag \(\@\) \{.*?^\})/ms;
ok($resolver,'webui.pm _resolve_ccss_yflag found');
eval "package YFlag; $resolver; 1" or die $@;

my $dir=tempdir(CLEANUP=>1);
my @cases=(
 # name, header lines, expected flag
 ['projector, no refresh field', qq(DISPLAY "Home Cinema"\nTECHNOLOGY "Laser Projector"\n), 'l'],
 ['projector named in DISPLAY only', qq(DISPLAY "DLP Projector"\nTECHNOLOGY "DLP"\n), 'l'],
 ['projector, refresh NO', qq(DISPLAY "X"\nTECHNOLOGY "Lamp Projector"\nDISPLAY_TYPE_REFRESH "NO"\n), 'l'],
 ['projector, refresh YES', qq(DISPLAY "X"\nTECHNOLOGY "Projector"\nDISPLAY_TYPE_REFRESH "YES"\n), 'c'],
 ['OLED, no refresh field', qq(DISPLAY "TV"\nTECHNOLOGY "WRGB OLED"\n), 'c'],
 ['LCD, no refresh field', qq(DISPLAY "Monitor"\nTECHNOLOGY "White LED IPS"\n), 'l'],
);
my $i=0;
for my $case (@cases) {
 my ($name,$header,$want)=@$case;
 my $file="$dir/case".($i++).".ccss";
 open my $fh,'>',$file or die $!;
 print $fh "CCSS   \n\n$header"."KEYWORD \"SPECTRAL_BANDS\"\nSPECTRAL_BANDS \"3\"\nBEGIN_DATA_FORMAT\nSAMPLE_ID\nEND_DATA_FORMAT\nBEGIN_DATA\n1\nEND_DATA\n";
 close $fh;
 for my $script (sort keys %blocks) {
  my $runner="$dir/select_$script";
  open my $rf,'>',$runner or die $!;
  print $rf "DISPLAY_TYPE=x\n$blocks{$script}printf %s \"\$DISPLAY_TYPE\"\n";
  close $rf;
  local $ENV{CCSS_FILE}=$file;
  my $out=`"$bash" "$runner" 2>&1`;
  is($out,$want,"$script: $name -> -y $want");
 }
 is(YFlag::_resolve_ccss_yflag($file),$want,"webui.pm: $name -> $want");
}
done_testing();
