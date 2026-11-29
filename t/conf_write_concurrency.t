#!/usr/bin/perl
# PGenerator.conf is rewritten by SET_PGENERATOR_CONF, one privileged process
# per call, and several callers fire at once (daemon threads, WebUI apply
# workers, TV/meter tools). The old writer read the file, edited it and
# renamed a fixed "$pattern_conf.tmp" into place with no lock: concurrent
# writers lost each other's keys and could rename each other's half-written
# staging file. locked_file_update() is the shared fix; these checks hammer
# it from many processes and pin set_pgenerator_conf() to it.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use POSIX ();
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";
do "$dir/file.pm";
BAIL_OUT("file.pm has no locked_file_update") unless defined &main::locked_file_update;

my $tmp  = tempdir(CLEANUP => 1);
my $conf = "$tmp/PGenerator.conf";
open(my $fh, '>', $conf) or die $!; print $fh "keep=1\n"; close $fh;

# Same edit shape as set_pgenerator_conf(): drop the key, append key=value.
sub set_key {
  my ($k, $v) = @_;
  return main::locked_file_update($conf, 10, sub {
    my $c = "";
    for (split(/^/, shift)) { next if /^$k=/; $c .= $_; }
    chomp $c;
    select(undef, undef, undef, 0.002);   # widen the read-modify-write window
    return "$c\n$k=$v\n";
  });
}

my $n = 40;
my @pids;
for my $i (1 .. $n) {
  my $pid = fork();
  die "fork: $!" unless defined $pid;
  if ($pid == 0) { POSIX::_exit(set_key("k$i", $i) ? 0 : 1); }
  push @pids, $pid;
}
my $failed = 0;
for (@pids) { waitpid($_, 0); $failed++ if $? != 0; }
is($failed, 0, "all $n concurrent writers report success");

open($fh, '<', $conf) or die $!; my @lines = <$fh>; close $fh;
my %got = map { /^(\w+)=(.*)$/ ? ($1 => $2) : () } @lines;
is(scalar(grep { defined $got{"k$_"} && $got{"k$_"} eq $_ } 1 .. $n), $n,
   'no writer lost another writer\'s key');
is($got{keep}, 1, 'pre-existing key survives');
is(scalar(grep { !/^\w+=.*\n\z/ } @lines), 0, 'every line is a whole key=value');

opendir(my $dh, $tmp) or die; my @left = grep { /\.tmp/ } readdir($dh); closedir $dh;
is(scalar(@left), 0, 'no staging files left behind');

# undef from the edit leaves the file untouched
my $before = do { local (@ARGV, $/) = $conf; <> };
ok(main::locked_file_update($conf, 1, sub { undef }), 'no-op edit succeeds');
is(do { local (@ARGV, $/) = $conf; <> }, $before, 'and does not rewrite');

# A held lock bounds the wait and nothing is written.
{
  require Fcntl;
  pipe(my $r, my $w) or die;
  my $pid = fork();
  if ($pid == 0) {
    close $r;
    open(my $l, '>>', "$conf.lock") or POSIX::_exit(2);
    flock($l, Fcntl::LOCK_EX()); syswrite($w, "x"); sleep 15; POSIX::_exit(0);
  }
  close $w; sysread($r, my $b, 1);
  my $t = time();
  ok(!main::locked_file_update($conf, 1, sub { "late=1\n" }), 'writer gives up while another holds the lock');
  cmp_ok(time() - $t, '<=', 3, 'within its timeout');
  kill 'TERM', $pid; waitpid($pid, 0);
  unlike(do { local (@ARGV, $/) = $conf; <> }, qr/^late=/m, 'and wrote nothing');
}

# The privileged writer goes through the helper, not a shared temp name.
my $cmd = do { local (@ARGV, $/) = "$Bin/../usr/bin/PGenerator_cmd.pl"; <> };
my ($body) = $cmd =~ /(sub set_pgenerator_conf \(\@\) \{.*?\n\})/s;
ok($body, 'found set_pgenerator_conf');
like($body // '', qr/locked_file_update\(\$pattern_conf,/, 'set_pgenerator_conf uses locked_file_update');
unlike($body // '', qr/"\$pattern_conf\.tmp"/, 'no shared fixed staging file');

done_testing();
