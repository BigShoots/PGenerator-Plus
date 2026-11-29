#!/usr/bin/perl
# The daemon can wedge for good when one thread forks while another makes
# perl grow its descriptor refcount table (realloc under the PerlIO mutex vs
# fork's atfork handlers holding malloc). MALLOC_ARENA_MAX does not prevent
# it and is ignored anyway in the capability start the init script uses. The
# guard is to grow that table once, before any thread starts, to the highest
# descriptor the process may use. The deadlock itself needs glibc 2.21 and
# real threads to reproduce; these checks pin what the guard must do and
# where it runs.
use strict;
use warnings;
use FindBin qw($Bin);
use POSIX ();
use Fcntl ();
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";
{ local $SIG{__WARN__} = sub {}; do "$dir/command.pm"; }
BAIL_OUT("command.pm has no perlio_fd_table_presize") unless defined &main::perlio_fd_table_presize;

sub open_fds {
  opendir(my $d, "/proc/self/fd") or return -1;
  my @f = grep { /^\d+$/ } readdir($d); closedir($d);
  return scalar(@f) - 1;    # minus the opendir handle itself
}

my $limit = POSIX::sysconf(POSIX::_SC_OPEN_MAX());
my $before = open_fds();
my $got = main::perlio_fd_table_presize();
ok($got >= 0, "presize reached a descriptor ($got)");
cmp_ok($got, '>', $limit - 66, 'it is at the top of the descriptor limit') if $limit && $limit <= 1048576;
is(open_fds(), $before, 'no descriptor is left open');

# A smaller explicit limit picks the descriptor just below it.
is(main::perlio_fd_table_presize(64), 63, 'explicit limit 64 reaches descriptor 63');

# A descriptor in use at the top is never touched; the next free one is used.
{
  open(my $src, '<', '/dev/null') or die;
  my $busy = fcntl($src, Fcntl::F_DUPFD(), 63); $busy = int($busy);
  is($busy, 63, 'test holds descriptor 63');
  my $r = main::perlio_fd_table_presize(64);
  isnt($r, 63, 'presize does not claim the busy descriptor');
  cmp_ok($r, '>=', 62, 'but still covers the top of the range');
  ok(-e "/proc/self/fd/63", 'the busy descriptor is still open');
  POSIX::close($busy);
}

is(main::perlio_fd_table_presize(0), -1, 'nonsense limit returns -1');

# Wiring: the daemon presizes after loading command.pm and before anything
# can create a thread (fork_pattern_daemon starts them all).
my $d = do { local (@ARGV, $/) = "$Bin/../usr/sbin/PGeneratord.pl"; <> };
my $call = index($d, '&perlio_fd_table_presize()');
ok($call > 0, 'PGeneratord.pl calls the presize');
ok($call > index($d, 'do "command.pm"'), 'after command.pm is loaded');
ok($call < index($d, '&get_conf();') && $call < index($d, "\nfork_pattern_daemon();"),
   'before the daemon starts any work or thread');
unlike(substr($d, 0, $call), qr/threads->create/, 'no thread is created before it');

done_testing();
