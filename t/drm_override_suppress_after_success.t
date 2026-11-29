#!/usr/bin/perl
# drm_override.so drops connector properties whose value it already sent,
# so page flips do not re-trigger infoframes. It used to count a value as
# sent before the atomic ioctl ran. When the kernel refused that commit, or
# drmIoctl() retried it after EINTR/EAGAIN, the properties had not been
# applied, yet every following commit had them filtered out as duplicates:
# max bpc / output format / Colorimetry / rgb quant range never reached the
# connector. A value must count as sent only once a commit carrying it has
# been accepted.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

require "$Bin/fixtures/drm_override_harness.pl";
my $exe=drm_override_harness_build(tempdir(CLEANUP=>1));
plan skip_all => 'no host C compiler for the drm_override harness' unless $exe;

my $conf="max_bpc=8\ncolor_format=0\ncolorimetry=2\nrgb_quant_range=1\ndv_status=0\n";
my %all=(101=>8,102=>0,103=>2,104=>1);

for my $case (['retry','EINTR retry',4],['refused','refused commit',22]) {
 my ($scenario,$what,$errno)=@$case;
 my @c=drm_override_harness_run($exe,$conf,$scenario);
 is(scalar(@c),3,"$what: three commits ran");
 is($c[0]{rc},-1,"$what: first commit fails");
 is($c[0]{errno},$errno,"$what: the caller sees the kernel's errno");
 is_deeply($c[0]{seen},\%all,"$what: first commit carried all four connector properties");
 is($c[1]{rc},0,"$what: next commit succeeds");
 is_deeply($c[1]{seen},\%all,"$what: next commit carries them again (nothing was applied yet)");
 is_deeply($c[2]{seen},{},"$what: once accepted, unchanged values are suppressed again");
}

# The source keeps the bookkeeping after the ioctl, gated on success.
{
 local $/;
 open(my $fh,'<',"$Bin/../usr/lib/drm_override.c") or die $!;
 my $c=<$fh>;
 close $fh;
 my ($check)=$c=~/(static int should_suppress\(.*?\n\})/s;
 ok(defined $check && $check!~/last_\w+\s*=[^=]/,'should_suppress() only compares, it does not record');
 like($c,qr/long atomic_ret = raw_ioctl\(fd, request, arg\);.*?if \(atomic_ret == 0 && !is_test\) \{.*?record_committed\(/s,
      'values are recorded after the atomic ioctl, only when it succeeded');
}

done_testing();
