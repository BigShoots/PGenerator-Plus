#!/usr/bin/perl
# pattern_generator_stop() used to re-send SIGTERM every 0.5 s until the
# renderer was gone. A renderer that ignores SIGTERM, or one stuck in
# uninterruptible sleep in the display driver (which not even SIGKILL ends),
# hung the calling daemon thread forever, and with it everything waiting on
# the renderer lock. Stop must escalate to SIGKILL, then give up within a
# bounded time, and a start must not pile a new renderer onto a stuck one.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use POSIX ();
use Time::HiRes qw(usleep time);
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";
our ($var_dir, $pattern_generator, $program_video_to_kill);
our @logged;
no warnings qw(redefine once prototype);
sub main::log { push @logged, $_[0]; }
{ local $SIG{__WARN__} = sub {}; do "$dir/command.pm"; }
BAIL_OUT("command.pm has no renderer_stuck_in_kernel") unless defined &main::renderer_stuck_in_kernel;

my $tmp = tempdir(CLEANUP => 1);
$var_dir = "$tmp/var"; mkdir $var_dir;
$pattern_generator = "$tmp/no-such-renderer";   # .dv variant is not executable
$program_video_to_kill = "";
*main::clean_files = sub { };
*main::video_program_stop = sub { };
$main::renderer_stop_term_secs = 1;
$main::renderer_stop_kill_secs = 1;

# Run stop in a child with a hard deadline so a regression to the old
# unbounded loop fails instead of hanging the suite.
sub stop_finishes_within {
  my ($secs) = @_;
  my $pid = fork();
  if ($pid == 0) {
    alarm($secs);
    main::pattern_generator_stop();
    POSIX::_exit(0);
  }
  waitpid($pid, 0);
  return $? == 0;
}

# --- a renderer that never goes away (pid that never exits) ---
*main::process_pid = sub { my ($n, $a) = @_; return ($a eq 'get' && $n eq $pattern_generator) ? "999999" : "" };
my $t0 = time();
ok(stop_finishes_within(15), 'stop returns even though the renderer never exits');
cmp_ok(time() - $t0, '<', 8, 'within the TERM + KILL budget');

# In-process to inspect the log lines.
@logged = ();
main::pattern_generator_stop();
ok((grep { /sending SIGKILL/ } @logged), 'escalation to SIGKILL is logged');
ok((grep { /stop gave up/ } @logged), 'and giving up is logged');

# --- a real process that ignores SIGTERM is killed with SIGKILL ---
{
  my $child = fork();
  if ($child == 0) { $SIG{TERM} = 'IGNORE'; sleep 60; POSIX::_exit(0); }
  usleep(200000);
  *main::process_pid = sub {
    my ($n, $a) = @_;
    return "" unless $a eq 'get' && $n eq $pattern_generator;
    return waitpid($child, POSIX::WNOHANG()) == 0 ? "$child" : "";
  };
  @logged = ();
  my $t = time();
  main::pattern_generator_stop();
  ok(waitpid($child, POSIX::WNOHANG()) == -1 || !kill(0, $child), 'TERM-ignoring renderer is gone');
  ok((grep { /sending SIGKILL/ } @logged), 'it took SIGKILL');
  ok(!(grep { /gave up/ } @logged), 'and stop did not give up');
  cmp_ok(time() - $t, '<', 5, 'promptly');
}

# --- a cooperative renderer exits on TERM, no escalation ---
{
  my $calls = 0;
  *main::process_pid = sub { my ($n, $a) = @_; return ($a eq 'get' && $n eq $pattern_generator && $calls++ < 1) ? "999999" : "" };
  @logged = ();
  main::pattern_generator_stop();
  ok(!(grep { /SIGKILL|gave up/ } @logged), 'renderer that exits on TERM needs no escalation');
}

# --- stuck-in-driver detection on a fake /proc ---
my $proc = "$tmp/proc";
sub fake {
  my ($pid, $comm, $state, $wchan) = @_;
  make_path("$proc/$pid");
  for (['comm', "$comm\n"], ['stat', "$pid ($comm) $state 1 1 1"], ['wchan', $wchan]) {
    open(my $fh, '>', "$proc/$pid/$_->[0]") or die; print $fh $_->[1]; close $fh;
  }
}
fake(200, 'PGeneratord', 'S', 'do_poll');
fake(201, 'bash', 'D', 'drm_modeset_lock');
is(main::renderer_stuck_in_kernel($proc, 0), "", 'sleeping renderer and non-renderer D task are not stuck');
fake(202, 'PGeneratord', 'D', 'io_schedule');
is(main::renderer_stuck_in_kernel($proc, 0), "", 'renderer in D outside the display driver is not stuck');
fake(203, 'PGeneratord.dv', 'D', 'drm_modeset_lock');
is(main::renderer_stuck_in_kernel($proc, 0), "203", 'renderer in D inside DRM is reported');

# --- a start refuses to spawn next to a stuck renderer ---
{
  my $starts = 0;
  *main::pattern_generator_is_running = sub { 0 };
  *main::pattern_generator_start_unlocked = sub { $starts++ };
  *main::renderer_stuck_in_kernel = sub { "203" };
  @logged = ();
  main::pattern_generator_start();
  is($starts, 0, 'start does not spawn while a renderer is stuck in the driver');
  ok((grep { /start refused.*203/ } @logged), 'and says why');
}

done_testing();
