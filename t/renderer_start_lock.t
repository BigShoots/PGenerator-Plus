#!/usr/bin/perl
# Renderer starts must be serialised across daemon threads and the forked
# WebUI apply workers. Two renderers racing their first atomic commit on one
# CRTC can oops the vc4 driver and leave a renderer stuck in the kernel.
#
# The old apply lock lived in $var_dir/running, which clean_files() empties on
# every renderer stop: a held lock file got unlinked, and the next worker
# flocked a fresh inode while the first still ran. These checks pin the lock
# location, its exclusivity across a clean, the start/stop lock semantics
# (re-entrant, skip-if-running, bounded wait) and the forked-child cleanup.
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Fcntl qw(:flock);
use POSIX ();
use Test::More;

my $dir = "$Bin/../usr/share/PGenerator";
our ($var_dir, @dir, $pattern_dynamic, $pattern_profile, $pattern_position,
     $pattern_screensaver, $pattern_start, $pattern_calman1, $pattern_calman2,
     $pattern_calman3, $pattern_calman4);
our @logged;
no warnings qw(redefine once prototype);
sub main::log { push @logged, $_[0]; }
{
  local $SIG{__WARN__} = sub {};
  do "$dir/file.pm";
  do "$dir/command.pm";
}
BAIL_OUT("command.pm has no renderer lock helpers") unless defined &main::pgen_lock_acquire;

my $tmp = tempdir(CLEANUP => 1);
$var_dir = "$tmp/var";
mkdir $var_dir; mkdir "$var_dir/running"; mkdir "$var_dir/frames"; mkdir "$var_dir/tmp";
$pattern_dynamic = $pattern_profile = $pattern_position = $pattern_screensaver = $pattern_start = "x";
$pattern_calman1 = $pattern_calman2 = $pattern_calman3 = $pattern_calman4 = "x";

# Try the lock from another process; returns 1 if it got it within $t seconds.
sub child_can_lock {
  my ($name, $t) = @_;
  my $pid = fork();
  die "fork: $!" unless defined $pid;
  if ($pid == 0) {
    my $fh = main::pgen_lock_acquire($name, $t);
    POSIX::_exit($fh ? 0 : 1);
  }
  waitpid($pid, 0);
  return ($? >> 8) == 0 ? 1 : 0;
}

# --- the lock file lives outside what clean_files() wipes ---
my $path = main::pgen_lock_path("webui-apply.lock");
like($path, qr{/locks/webui-apply\.lock$}, 'apply lock lives in $var_dir/locks');
unlike($path, qr{/running/}, 'apply lock is not in running/');

my $held = main::pgen_lock_acquire("webui-apply.lock", 1);
ok($held, 'first holder acquires the apply lock');
is(child_can_lock("webui-apply.lock", 1), 0, 'a second process cannot take it');
{ local $SIG{__WARN__} = sub {}; main::clean_files(); }
ok(-e $path, 'clean_files() leaves the held lock file in place');
is(child_can_lock("webui-apply.lock", 1), 0, 'and the lock is still exclusive after a clean');
close($held);
is(child_can_lock("webui-apply.lock", 1), 1, 'released lock can be taken');

# --- the WebUI worker uses the shared helper, not a file in running/ ---
my $webui = do { local (@ARGV, $/) = "$dir/webui.pm"; <> };
unlike($webui, qr{running/webui-apply\.lock}, 'webui.pm no longer locks a file in running/');
like($webui, qr{pgen_drop_inherited_locks\(\);.*?pgen_lock_acquire\("webui-apply\.lock"}s,
     'apply worker drops inherited locks before taking the apply lock');

# --- start: serialised, skip when running, re-entrant ---
my ($running, $starts, $nested) = (0, 0, 0);
*main::pattern_generator_is_running = sub { $running };
*main::pattern_generator_start_unlocked = sub {
  $starts++;
  is(child_can_lock("renderer.lock", 0), 0, 'renderer lock is held across the start body') if $starts == 1;
  main::pattern_generator_start(1) if $nested;   # re-entry must not deadlock
};
main::pattern_generator_start();
is($starts, 1, 'start runs when no renderer is running');
is(child_can_lock("renderer.lock", 0), 1, 'renderer lock released after start');

$running = 1; $starts = 0;
main::pattern_generator_start();
is($starts, 0, 'start is skipped while a renderer is already running');
ok((grep { /already running/ } @logged), 'and the skip is logged');

$running = 0; $starts = 0; $nested = 1;
*main::pattern_generator_start_unlocked = sub {
  $starts++;
  if ($nested) { $nested = 0; main::pattern_generator_start(1); }
};
my $t0 = time();
main::pattern_generator_start();
is($starts, 2, 'nested start in the same thread re-enters instead of deadlocking');
cmp_ok(time() - $t0, '<', 3, 'without waiting for the timeout');
is(child_can_lock("renderer.lock", 0), 1, 'lock fully released after nested use');

# --- a die inside the body still releases the lock ---
*main::pattern_generator_start_unlocked = sub { die "boom\n" };
eval { main::pattern_generator_start() };
is($@, "boom\n", 'errors propagate');
is(child_can_lock("renderer.lock", 0), 1, 'and the lock is released on the error path');

# --- bounded wait: a stuck holder makes start give up, not hang ---
{
  pipe(my $r, my $w) or die;
  my $pid = fork();
  if ($pid == 0) {
    close $r;
    my $fh = main::pgen_lock_acquire("renderer.lock", 1);
    syswrite($w, "x"); sleep 6; POSIX::_exit(0);
  }
  close $w; sysread($r, my $b, 1);
  local $main::renderer_lock_timeout = 1;
  $starts = 0;
  *main::pattern_generator_start_unlocked = sub { $starts++ };
  my $t = time();
  main::pattern_generator_start();
  is($starts, 0, 'start does not run while another process holds the lock');
  cmp_ok(time() - $t, '<=', 3, 'and gives up after the timeout');
  ok((grep { /start refused/ } @logged), 'refusal is logged');

  my $stops = 0;
  *main::pattern_generator_stop_unlocked = sub { $stops++ };
  main::pattern_generator_stop();
  is($stops, 1, 'stop still proceeds after the lock timeout');
  kill 'TERM', $pid; waitpid($pid, 0);
}

# --- a forked child drops lock descriptors it inherited ---
{
  my $fh = main::pgen_lock_acquire("renderer.lock", 1);
  ok($fh, 'parent holds a lock');
  pipe(my $r, my $w) or die;
  my $pid = fork();
  if ($pid == 0) {
    close $r;
    main::pgen_drop_inherited_locks();
    syswrite($w, "d"); sleep 6; POSIX::_exit(0);
  }
  close $w; sysread($r, my $b, 1);
  close($fh);   # parent releases; only the child's copy could keep it held
  is(child_can_lock("renderer.lock", 1), 1, 'lock is free once the owner closes, child copy dropped');
  kill 'TERM', $pid; waitpid($pid, 0);
}

# --- an unusable lock file degrades to unserialised, never to "no renderer" ---
{
  my $lockpath = main::pgen_lock_path("renderer.lock");
  unlink $lockpath; mkdir $lockpath;      # a directory cannot be opened for append
  my $starts = 0;
  *main::pattern_generator_is_running = sub { 0 };
  *main::pattern_generator_start_unlocked = sub { $starts++ };
  @logged = ();
  main::pattern_generator_start();
  is($starts, 1, 'start still runs when the lock file cannot be opened');
  ok((grep { /without start\/stop serialisation/ } @logged), 'and the fallback is logged');
  main::pattern_generator_start();
  is($starts, 2, 'and the fallback leaves no stale lock depth behind');
  rmdir $lockpath;
}

done_testing();
