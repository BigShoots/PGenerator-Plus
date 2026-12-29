package PGAutomationProcessing;
use strict;
use warnings;
use JSON::PP ();
use Time::HiRes qw(time);
use PGLGCapabilities qw(lg_setting_values_agree lg_best_settings_plan);

# One name per picture mode, whichever of its names was used. The TV reports
# Dolby Vision Filmmaker as dolbyHdrCinema. The Dolby prefix stays, so an SDR
# Filmmaker name never matches a Dolby Vision mode.
sub mode_token {
 my $mode=lc($_[0]//'');
 $mode=~s/[\s_-]+//g;
 $mode=~s/^dolbyvision/dolbyhdr/;
 $mode='dolbyhdrcinema' if $mode=~/^dolbyhdr(?:filmmaker(?:mode)?|cinemadark)$/;
 $mode='dolbyhdrcinemabright' if $mode eq 'dolbyhdrcinemahome';
 $mode='normal' if $mode eq 'standard';
 return $mode;
}

# Only queue-requested processing controls, never luminance, gamut or a mode
# substitution. Called between calibration transitions and meter readings.
sub agrees {
 my ($a,$b,$key)=@_;
 return 0 if !defined($a) || !defined($b) || ref($a) || ref($b);
 if($key eq 'pictureMode') {
  ($a,$b)=map {mode_token($_)} ($a,$b);
 }
 return abs($a-$b)<=0.1 if "$a"=~/^-?\d+(?:\.\d+)?$/ && "$b"=~/^-?\d+(?:\.\d+)?$/;
 return lc("$a") eq lc("$b");
}

# Client budgets for the two TV conversations this check makes. The daemon
# gives the helper 60 s for a read and 45 s for a lone write, and both queue
# behind whatever else holds the TV helper gate (a 19-key readback is 26-60 s
# on the G3), so the client must outwait the queue as well as the helper.
# 18 Sep 2026: a restore write that timed out at 45 s landed on the TV six
# seconds later and the job was failed for a write that had succeeded.
our $READ_TIMEOUT=90;
our $WRITE_TIMEOUT=120;
# After a write whose outcome is unknown (client timeout, daemon unreachable),
# poll the TV for this long before calling the restore a failure. The window
# is two full read budgets so a confirm read that itself times out behind
# the gate still leaves room for a second attempt.
our $CONFIRM_WINDOW=180;
our $CONFIRM_INTERVAL=5;
# A readback that fails in transport (never a TV answer) is retried this many
# times before the check gives up; the daemon can hold the TV gate for up to
# about four minutes when a helper times out and reconnects.
our $READ_ATTEMPTS=3;
# One enforce call starts no further write or verification read once this
# many seconds have passed, whatever the retries and the confirm window
# would otherwise allow (about 44 minutes in the worst case for six
# controls); a TV that stays unreachable this long is a failure, not a
# queue. A conversation already in flight still runs to its own timeout.
our $ENFORCE_BUDGET=600;

# A result that says nothing about what the TV did: the request may still
# be queued or in flight on the daemon, or the daemon's own helper timed out
# after sending the write ("LG TV did not finish writing ... within 45s").
# A TV rejection or a stop request is a known outcome and is never retried.
sub outcome_unknown {
 my ($r)=@_;
 return 0 if ref($r) ne 'HASH' || ($r->{status}||'') eq 'ok';
 my $message=$r->{message}||'';
 return 0 if $message=~/cancel/i;
 return $message=~/timed out|unavailable|read failed|no response|did not (?:answer|finish)|connection (?:reset|refused|closed)/i ? 1 : 0;
}
sub write_outcome_unknown { return outcome_unknown(@_); }

# One settings readback through the daemon, retried on transport failure
# only. A stop request or a TV answer of any kind returns at once.
sub read_settings {
 my ($api,$config,$keys,$deadline)=@_;
 my $r={};
 for my $attempt (1..$READ_ATTEMPTS) {
  $r=$api->('POST','/api/lg/picture-settings',{
   keys=>$keys,picture_mode=>$config->{picture_mode},signal_mode=>$config->{signal_mode},
   category=>'picture',include_current_input=>JSON::PP::true,tv_input=>$config->{tv_input}||'',
  },$READ_TIMEOUT);
  $r={} if ref($r) ne 'HASH';
  last if !outcome_unknown($r);
  last if defined($deadline) && time()>=$deadline;
 }
 return $r;
}

# Read one control (and the picture mode) until it shows the expected value
# or the window closes. A differing value is not final until the window
# closes, because the write may still be queued behind the helper gate.
sub confirm_by_readback {
 my ($api,$config,$key,$expected,$limit)=@_;
 my $deadline=time()+$CONFIRM_WINDOW;
 $deadline=$limit if defined($limit) && $limit<$deadline;
 my $observed;
 while(1) {
  my $r=read_settings($api,$config,[$key,'pictureMode'],$deadline);
  return (0,undef,'cancelled') if ($r->{message}||'')=~/cancel/i;
  my $values=$r->{picture_settings}||$r->{settings};
  my $usable=($r->{status}||'') eq 'ok' && ref($values) eq 'HASH'
   && (($config->{tv_input}||'') eq '' || ($r->{current_input}||'') eq $config->{tv_input})
   && !(ref($r->{unsupported_picture_keys}) eq 'HASH' && exists($r->{unsupported_picture_keys}{$key}))
   && !(($r->{virtual_picture_settings}||$r->{manual_confirmation_required}) && !grep {$_ eq $key} @{$r->{supported_picture_keys}||[]});
  if($usable && defined($values->{$key})) {
   $observed=$values->{$key};
   my $mode_ok=!defined($values->{pictureMode}) || agrees($config->{picture_mode},$values->{pictureMode},'pictureMode');
   return (1,$observed,'TV readback confirms the value') if $mode_ok && agrees($expected,$observed,$key);
  }
  last if time()>=$deadline;
  sleep($CONFIRM_INTERVAL) if $CONFIRM_INTERVAL>0;
 }
 return (0,$observed,defined($observed)?'TV readback still differs after the write':'TV readback unavailable after the write');
}

sub enforce {
 my ($config,$state,$epoch,$api,$log)=@_;
 my $requested=$config->{automation_processing_settings};
 return 1 if ref($requested) ne 'HASH' || !keys %$requested;
 return 1 if defined($state->{automation_processing_epoch}) && $state->{automation_processing_epoch}==$epoch;
 my %expected=%$requested;
 die "Invalid automation processing control\n" if grep {!/^(?:smoothGradation|noiseReduction|mpegNoiseReduction|superResolution|sharpness|realCinema)$/} keys %expected;
 die "Missing automation picture mode\n" if !$config->{picture_mode};
 $expected{pictureMode}=$config->{picture_mode};
 my $point="3d-processing-transition-$epoch";
 my $budget_deadline=time()+$ENFORCE_BUDGET;
 my $record=sub {
  my ($key,$observed,$result,$reason,$operation)=@_;
  push @{$state->{automation_processing_checks}}, {
   key=>$key,expected=>$expected{$key},observed=>$observed,result=>$result,
   reason=>$reason,operation=>$operation||'readback',category=>'picture',
   verified=>$result eq 'verified'?JSON::PP::true:JSON::PP::false,
   timestamp=>time(),checkpoint=>$point,
  };
 };
 my $mode=$api->('GET','/api/lg/status',undef,30);
 die "Processing settings check: calibration mode unavailable\n"
  if ref($mode) ne 'HASH' || ($mode->{status}||'') ne 'ok' || $mode->{disconnected} || !exists $mode->{calibration_mode};
 my $read=sub {
  my $r=read_settings($api,$config,[sort keys %expected],$budget_deadline);
  my $values=$r->{picture_settings}||$r->{settings};
  my $unavailable=($r->{status}||'') ne 'ok' || ref($values) ne 'HASH'
   || (($config->{tv_input}||'') ne '' && ($r->{current_input}||'') ne $config->{tv_input});
  my %native=map {$_=>1} @{$r->{supported_picture_keys}||[]};
  my $virtual=$r->{virtual_picture_settings} || $r->{manual_confirmation_required};
  my $best=lg_best_settings_plan($r->{lg_generation},$requested,$r,
   category=>'picture',signal_mode=>$config->{signal_mode},picture_mode=>$config->{picture_mode},tv_input=>$config->{tv_input});
  my $frozen=$config->{preflight_generation_profile}{capability_profile_hash}||'';
  my $mode_unverified=0;
  my @bad;
  for my $key (sort keys %expected) {
   my $unsupported=ref($r->{unsupported_picture_keys}) eq 'HASH' && exists($r->{unsupported_picture_keys}{$key});
   my $has=!$unavailable && !$unsupported && (!$virtual || $native{$key}) && exists($values->{$key}) && defined($values->{$key});
   if($key eq 'pictureMode' && !$has && !$unavailable && $virtual && $best->{active}
      && $frozen ne '' && $best->{capability_profile_hash} eq $frozen) {
    $mode_unverified=1;
    $record->($key,undef,'unverifiable','TV matrix permits unavailable mode readback; no processing rewrites are allowed without confirmed mode');
    next;
   }
   my $ok=$has && agrees($expected{$key},$values->{$key},$key);
   my $contract=ref($r->{setting_contracts}) eq 'HASH' ? $r->{setting_contracts}{$key} : undef;
   $ok=$has && lg_setting_values_agree($contract,$expected{$key},$values->{$key})
    if($key ne 'pictureMode' && ref($contract) eq 'HASH');
   my $reason=$ok?'TV readback matches the requested value':!$has
    ? ($r->{message}||'Processing setting readback unavailable') : 'TV value differs after calibration transition';
   $record->($key,$has?$values->{$key}:undef,$ok?'verified':$has?'mismatch':'unverifiable',$reason);
   die "Processing settings check: $key cannot be verified: $reason\n" if !$has;
   push @bad,$key if !$ok;
  }
  die "Processing settings check: picture mode differs; no settings rewritten\n" if grep {$_ eq 'pictureMode'} @bad;
  die "Processing settings check: picture mode is unverified and a processing value differs; no settings rewritten\n"
   if($mode_unverified && @bad);
  if($mode_unverified) {
   my $warning='Native processing values matched, but the TV matrix cannot verify picture mode; no settings were rewritten.';
   $log->($warning);
   push @{$state->{automation_processing_warnings}},$warning
    if !grep {$_ eq $warning} @{$state->{automation_processing_warnings}||[]};
  }
  return (\@bad,$values);
 };
 $log->('Checking queued processing settings after calibration transition');
 my ($bad,$values)=$read->();
 my $over_budget=sub { die "Processing settings check: TV did not respond within the check budget\n" if time()>=$budget_deadline; };
 if(@$bad) {
  for my $key (@$bad) {
   $over_budget->();
   my $r=$api->('POST','/api/lg/picture-settings/set',{
    settings=>{$key=>$expected{$key}},readback_keys=>[$key,'pictureMode'],
    picture_mode=>$config->{picture_mode},signal_mode=>$config->{signal_mode},category=>'picture',
    tv_input=>$config->{tv_input}||'',
    keep_calibration_mode=>$mode->{calibration_mode}?JSON::PP::true:JSON::PP::false,
    calibration_mode_active=>$mode->{calibration_mode}?JSON::PP::true:JSON::PP::false,
   },$WRITE_TIMEOUT);
   $r={} if ref($r) ne 'HASH';
   my $ok=($r->{status}||'') eq 'ok'
    && (!exists($r->{verification_state}) || ($r->{verification_state}||'') eq 'verified');
   my $observed;
   my $reason=$ok?'Restoring requested processing setting before further measurements':$r->{message}||'TV rejected restoration';
   if(!$ok && write_outcome_unknown($r)) {
    # The write may have landed after the client stopped waiting. Ask the TV
    # before treating a lost reply as a rejection.
    $log->("Restore write for $key returned no result ($reason); confirming by readback");
    my ($confirmed,$seen,$why)=confirm_by_readback($api,$config,$key,$expected{$key},$budget_deadline);
    $observed=$seen;
    if($confirmed) {
     $ok=1;
     $reason="Write reply lost ($r->{message}); $why";
    } else {
     $reason="$reason; $why";
    }
   }
   $record->($key,$observed,$ok?'applied':'apply-failed',$reason,'write');
   die "Processing settings check: failed to restore $key\n" if !$ok;
  }
  for(1..2) {
   $over_budget->();
   my ($remaining)=$read->();
   die 'Processing settings did not remain restored: '.join(', ',@$remaining)."\n" if @$remaining;
  }
  my $after=$api->('GET','/api/lg/status',undef,30);
  die "Processing settings check: calibration mode changed during restoration\n"
   if ref($after) ne 'HASH' || ($after->{status}||'') ne 'ok' || $after->{disconnected}
    || !exists($after->{calibration_mode}) || !!$after->{calibration_mode} != !!$mode->{calibration_mode};
  for my $key (@$bad) {
   my $message="Restored $key to $expected{$key} after calibration transition; checked before further measurements";
   $log->($message);
   push @{$state->{automation_processing_warnings}},$message
    if !grep {$_ eq $message} @{$state->{automation_processing_warnings}||[]};
  }
 }
 $state->{automation_processing_epoch}=$epoch;
 return 1;
}

# Opening calibration mode makes the TV set its own Color Gamut to Wide, and
# closing it leaves it there. The calibration data decides the colours either
# way, so a finished run puts back what the user had. The TV helper notes that
# before the first calibration start (lg_note_gamut_before_calibration). Call
# this after the last calibration session of the run has closed. Never fails the
# run: returns a sentence for the user when the TV reports another value,
# otherwise ''.
sub restore_gamut {
 my ($config,$state,$api,$log)=@_;
 # The control does not exist in Dolby Vision.
 return '' if ref($config) ne 'HASH' || lc($config->{signal_mode}||'') eq 'dv';
 my $r=eval { $api->('POST','/api/lg/picture-settings/set',{
  settings=>{colorGamut=>'before_calibration'},readback_keys=>['colorGamut','pictureMode'],
  picture_mode=>$config->{picture_mode}||'',signal_mode=>$config->{signal_mode}||'sdr',category=>'picture',
  tv_input=>$config->{tv_input}||'',
  keep_calibration_mode=>JSON::PP::false,calibration_mode_active=>JSON::PP::false,
 },60) };
 $r={message=>$@||'no response'} if ref($r) ne 'HASH';
 # A stopped run does not wait for answers, but the TV still gets the command.
 if(($r->{message}||'') eq 'cancelled') {
  $log->('TV Color Gamut: sent back to what it was before the calibration; the run was stopped, so the answer was not read');
  return '';
 }
 if($r->{gamut_unchanged}) {
  $state->{color_gamut_restored}=JSON::PP::true if ref($state) eq 'HASH';
  $log->('TV Color Gamut: nothing to put back');
  return '';
 }
 my $want=ref($r->{applied}) eq 'HASH' ? $r->{applied}{colorGamut} : undef;
 my $seen=ref($r->{picture_settings}) eq 'HASH' ? $r->{picture_settings}{colorGamut} : undef;
 ($want,$seen)=map { ref($_) ? undef : $_ } ($want,$seen);
 my $ok=($r->{status}||'') eq 'ok' && (!defined($seen) || !defined($want) || agrees($want,$seen,'colorGamut'));
 $state->{color_gamut_restored}=$ok ? JSON::PP::true : JSON::PP::false if ref($state) eq 'HASH';
 my $name=ucfirst($want//'what it was before the calibration');
 $log->('TV Color Gamut '.($ok ? 'set back to '.$name : 'NOT set back to '.$name.': '.($r->{message}||'the TV reports '.($seen//'no value'))));
 restore_gamut_other_resolution($config,$state,$api,$log,$want,$r->{active_picture_mode}||$config->{picture_mode}||'') if $ok && defined($want);
 return $ok || !defined($seen) || !defined($want) ? '' : "The TV's Color Gamut is still \u$seen; set it to \u$want in the TV menu.";
}

# A TV keeps separate picture settings, the picture mode included, for 4K and
# for lower resolutions. Calibration mode sets Color Gamut to Wide in both, and
# a menu write reaches only the one on screen. So the output goes to the other
# resolution for a moment, sets it there and comes back. Never fails the run.
our $OTHER_RESOLUTION_SETTLE=5;
our $OTHER_RESOLUTION_PAUSE=0.5;
sub restore_gamut_other_resolution {
 my ($config,$state,$api,$log,$want,$mode)=@_;
 my $signal=lc($config->{signal_mode}||'sdr');
 my $modes=eval { $api->('GET','/api/modes/other-resolution',undef,15) };
 my ($home,$away)=ref($modes) eq 'HASH' ? ($modes->{mode},$modes->{other}) : ();
 if(($home//'') !~ /^\d+x\d+/ || ($away//'') !~ /^\d+x\d+/) {
  $log->('TV Color Gamut: the other resolution was not set, the display offers none');
  return 0;
 }
 my $pause=sub { select(undef,undef,undef,$_[0]) if $_[0]>0 };
 my $go=sub {
  my ($timing)=@_;
  my $reply=$api->('POST','/api/config',{mode_idx=>$timing},40);
  die(((ref($reply) eq 'HASH' && $reply->{message})||'no answer')."\n") if ref($reply) ne 'HASH' || ($reply->{status}||'') ne 'ok';
  die "the display no longer offers $timing\n" if !$reply->{restart};
  my $id=$reply->{restart_id}||'';
  for(my $try=0;$id ne '' && $try<90;$try++) {
   my $now=$api->('GET','/api/restart/status?id='.$id,undef,10);
   my $at=ref($now) eq 'HASH' ? $now->{state}||'' : '';
   last if $at eq 'ready';
   die(($now->{message}||'the renderer did not restart')."\n") if $at eq 'error';
   $pause->($OTHER_RESOLUTION_PAUSE);
  }
  $pause->($OTHER_RESOLUTION_SETTLE);
 };
 my $set=sub {
  my ($settings)=@_;
  my ($key)=keys(%$settings);
  my $reply;
  # The TV can still be busy with the new signal.
  for my $try (1..3) {
   $reply=$api->('POST','/api/lg/picture-settings/set',{settings=>$settings,readback_keys=>[$key],
    picture_mode=>$mode,signal_mode=>$signal,category=>'picture',tv_input=>$config->{tv_input}||'',
    keep_calibration_mode=>JSON::PP::false,calibration_mode_active=>JSON::PP::false},60);
   return 1 if ref($reply) eq 'HASH' && ($reply->{status}||'') eq 'ok';
   $pause->($OTHER_RESOLUTION_PAUSE*4);
  }
  die(((ref($reply) eq 'HASH' && $reply->{message})||'no answer')."\n");
 };
 my $done=eval {
  $go->($away);
  my $found=$api->('POST','/api/lg/picture-settings',{keys=>['pictureMode'],signal_mode=>$signal,tv_input=>$config->{tv_input}||''},40);
  my $was=ref($found) eq 'HASH' && ref($found->{picture_settings}) eq 'HASH' ? $found->{picture_settings}{pictureMode}||'' : '';
  my $switch=$mode ne '' && lc($was) ne lc($mode);
  $set->({pictureMode=>$mode}) if $switch;
  # For a few seconds after the mode changes the TV still works on the settings
  # of the resolution it came from, and a write there reads back as done. So it
  # gets time first, and the value is read once more a little later.
  $pause->($OTHER_RESOLUTION_SETTLE) if $switch;
  my $ok=eval {
   my $seen='';
   for my $try (1..3) {
    $set->({colorGamut=>$want});
    $pause->($OTHER_RESOLUTION_SETTLE/2);
    my $now=$api->('POST','/api/lg/picture-settings',{keys=>['colorGamut'],signal_mode=>$signal,tv_input=>$config->{tv_input}||''},40);
    $seen=ref($now) eq 'HASH' && ref($now->{picture_settings}) eq 'HASH' ? $now->{picture_settings}{colorGamut}//'' : '';
    last if $seen eq '' || ref($seen) || agrees($want,$seen,'colorGamut');
    die "the TV still reports ".ucfirst($seen)."\n" if $try==3;
   }
   1;
  };
  my $why=$@;
  # The viewer's own choice for this resolution stays.
  $set->({pictureMode=>$was}) if $switch && $was ne '';
  die $why if !$ok;
  1;
 };
 my $error=$@;
 my $back=0;
 for my $try (1..3) { last if $back=eval { $go->($home); 1 }; }
 $error=~s/\s+\z//;
 $state->{color_gamut_other_resolution}=$done ? JSON::PP::true : JSON::PP::false if ref($state) eq 'HASH';
 $log->('TV Color Gamut '.($done ? 'set to '.ucfirst($want).' for the other resolution too' : 'not set for the other resolution: '.($error||'unknown')));
 $log->('Output resolution: could not return to the one used for the calibration') if !$back;
 return $done ? 1 : 0;
}
1;
