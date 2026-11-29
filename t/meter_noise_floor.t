# RGB balance meter noise: per-meter model converted to each view's plotted
# units, Measured-mode burst rules, settings migration, and the chart
# whiskers matching the 'within noise' test (t/js/meter_noise_floor.js).
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
my $node=`sh -c 'command -v node || command -v nodejs' 2>/dev/null`;chomp $node;
plan skip_all=>'Node is not installed' if !$node;
my $output=`"$node" "$Bin/js/meter_noise_floor.js" 2>&1`;
is($?,0,'meter noise model, measured refinement and chart whiskers') or diag $output;
like($output,qr/^PASS meter noise floor/m,'meter noise checks exercised');
done_testing();
