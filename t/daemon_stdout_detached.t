#!/usr/bin/perl
# The forked daemon must not keep its starter's stdout. &log echoes every
# line to stdout; after a boot or a watchdog restart that stdout is a log file
# in /tmp, and the watchdog trims its log by rename, so the daemon would go
# on writing a deleted inode until the disk fills with nothing visible.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use POSIX ();
use Test::More;

my $src = do { local (@ARGV, $/) = "$Bin/../usr/share/PGenerator/daemon.pm"; <> };
my ($child) = $src =~ /sub fork_pattern_daemon \(\@\) \{.*?if\(fork\(\) == 0 \)\{(.*?)\n \}/s;
ok($child, 'found the forked daemon body');
$child //= '';
my $redir = index($child, 'open(STDOUT,">","/dev/null");');
ok($redir >= 0, 'daemon child sends stdout to /dev/null');
ok($redir < index($child, '&pattern_generator_start();'), 'before starting the renderer');
ok($redir < index($child, 'threads->create'), 'before any thread is created');

# Behaviour of the same statement in a forked child: whatever the child
# prints must not land in the log file the starter handed down as stdout
# (if it did, a later trim-by-rename would leave it writing a deleted file).
my ($stmt) = $child =~ /(open\(STDOUT,">","\/dev\/null"\);)/;
$stmt //= '1;';
my $tmp = tempdir(CLEANUP => 1);
my $log = "$tmp/starter.log";
open(my $save, '>&', \*STDOUT) or die;
open(STDOUT, '>>', $log) or die;
my $pid = fork();
if ($pid == 0) {
  eval $stmt;
  $| = 1;
  print "daemon chatter\n" for 1 .. 100;
  POSIX::_exit(0);
}
open(STDOUT, '>&', $save) or die;
waitpid($pid, 0);
is(-s $log, 0, 'nothing the daemon prints reaches the starter log');

done_testing();
