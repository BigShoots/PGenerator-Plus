use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;

# spotread's -y selector comes from $_dtype_info. "p" is not a selector the
# i1d3 family (i1Display Pro / ColorMunki Display) offers -- it lists only
# n|l and r|c -- so a display type mapped to "p" made spotread exit with its
# usage text before any reading, with or without a CCSS on -X.
open(my $fh,'<',"$Bin/../usr/share/PGenerator/webui.pm") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
$src=~s/\r//g;
my ($block)=$src=~/^my \$_dtype_info=\{\n(.*?)^\};/ms;
ok($block,'found the $_dtype_info display technology map');
my %entry;
while(($block//'')=~/^\s*"([^"]+)"\s*=>\s*\["([^"]*)",\s*"([^"]*)"\]/mg) { $entry{$1}=[$2,$3]; }
ok(scalar(keys %entry)>10,'parsed the map entries');
my @bad=grep { $entry{$_}[0] eq 'p' } sort keys %entry;
is_deeply(\@bad,[],'no display type selects spotread -y p');
is($entry{projector}[0],'l','projector measures as non-refresh');
is($entry{p}[0],'l','a stored legacy "p" selector measures as non-refresh too');
is($entry{projector_ccss}[1],'ProjectorFamily_07Feb11.ccss','projector CCSS correction is kept');
my %ok=map { $_=>1 } qw(l c n r);
my @odd=grep { !$ok{$entry{$_}[0]} } sort keys %entry;
is_deeply(\@odd,[],'every selector is one the i1d3 family accepts (l|n, c|r)');
done_testing();
